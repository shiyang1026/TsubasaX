package tlsutil

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

const DefaultSelfSignedValidity = 3650 * 24 * time.Hour

type CertInfo struct {
	Subject       string    `json:"subject"`
	Issuer        string    `json:"issuer"`
	DNSNames      []string  `json:"dns_names,omitempty"`
	IPAddresses   []string  `json:"ip_addresses,omitempty"`
	NotBefore     time.Time `json:"not_before"`
	NotAfter      time.Time `json:"not_after"`
	SHA256Pin     string    `json:"sha256_pin"`
	SelfSigned    bool      `json:"self_signed"`
	DaysRemaining float64   `json:"days_remaining"`
}

func GenerateSelfSigned(sni, publicHost string, validFor time.Duration) ([]byte, []byte, CertInfo, error) {
	sni = strings.TrimSpace(sni)
	if sni == "" {
		return nil, nil, CertInfo{}, errors.New("sni must not be empty for self-signed certificate")
	}
	if validFor <= 0 {
		validFor = DefaultSelfSignedValidity
	}

	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, CertInfo{}, fmt.Errorf("generate ecdsa key: %w", err)
	}

	serialLimit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, serialLimit)
	if err != nil {
		return nil, nil, CertInfo{}, fmt.Errorf("generate serial number: %w", err)
	}

	now := time.Now().UTC()
	dnsNames := []string{sni}
	var ipAddrs []net.IP
	if host := strings.TrimSpace(publicHost); host != "" {
		if ip := net.ParseIP(host); ip != nil {
			ipAddrs = append(ipAddrs, ip)
		} else if !slices.Contains(dnsNames, host) {
			dnsNames = append(dnsNames, host)
		}
	}

	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   sni,
			Organization: []string{"tsubasax-node"},
		},
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.Add(validFor),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		DNSNames:              dnsNames,
		IPAddresses:           ipAddrs,
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		return nil, nil, CertInfo{}, fmt.Errorf("create self-signed certificate: %w", err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		return nil, nil, CertInfo{}, fmt.Errorf("marshal private key: %w", err)
	}

	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})

	info, err := InspectCertPEM(certPEM, keyPEM, now)
	if err != nil {
		return nil, nil, CertInfo{}, err
	}
	return certPEM, keyPEM, info, nil
}

// CertSPKISHA256Pin returns the lowercase 64-hex SHA-256 digest of the certificate's
// SubjectPublicKeyInfo (SPKI) DER encoding, matching sing-box certificate_public_key_sha256.
func CertSPKISHA256Pin(cert *x509.Certificate) (string, error) {
	if cert == nil {
		return "", errors.New("certificate is nil")
	}
	spkiDER, err := x509.MarshalPKIXPublicKey(cert.PublicKey)
	if err != nil {
		return "", fmt.Errorf("marshal certificate public key: %w", err)
	}
	sum := sha256.Sum256(spkiDER)
	return hex.EncodeToString(sum[:]), nil
}

func InspectCertPEM(certPEM, keyPEM []byte, now time.Time) (CertInfo, error) {
	if _, err := tls.X509KeyPair(certPEM, keyPEM); err != nil {
		return CertInfo{}, fmt.Errorf("invalid certificate/key pair: %w", err)
	}
	block, _ := pem.Decode(certPEM)
	if block == nil || block.Type != "CERTIFICATE" {
		return CertInfo{}, errors.New("failed to decode PEM certificate block")
	}
	leaf, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return CertInfo{}, fmt.Errorf("parse x509 certificate: %w", err)
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	pin, err := CertSPKISHA256Pin(leaf)
	if err != nil {
		return CertInfo{}, err
	}
	ips := make([]string, 0, len(leaf.IPAddresses))
	for _, ip := range leaf.IPAddresses {
		ips = append(ips, ip.String())
	}
	selfSigned := bytes.Equal(leaf.RawIssuer, leaf.RawSubject) &&
		leaf.CheckSignature(leaf.SignatureAlgorithm, leaf.RawTBSCertificate, leaf.Signature) == nil
	return CertInfo{
		Subject:       leaf.Subject.CommonName,
		Issuer:        leaf.Issuer.CommonName,
		DNSNames:      slices.Clone(leaf.DNSNames),
		IPAddresses:   ips,
		NotBefore:     leaf.NotBefore.UTC(),
		NotAfter:      leaf.NotAfter.UTC(),
		SHA256Pin:     pin,
		SelfSigned:    selfSigned,
		DaysRemaining: leaf.NotAfter.Sub(now).Hours() / 24,
	}, nil
}

func InspectCertFile(certPath, keyPath string, now time.Time) (CertInfo, error) {
	certPEM, err := os.ReadFile(certPath)
	if err != nil {
		return CertInfo{}, fmt.Errorf("read certificate %s: %w", certPath, err)
	}
	keyPEM, err := os.ReadFile(keyPath)
	if err != nil {
		return CertInfo{}, fmt.Errorf("read private key %s: %w", keyPath, err)
	}
	return InspectCertPEM(certPEM, keyPEM, now)
}

func WriteCertPairAtomic(certPath, keyPath string, certPEM, keyPEM []byte) (CertInfo, error) {
	info, err := InspectCertPEM(certPEM, keyPEM, time.Now().UTC())
	if err != nil {
		return CertInfo{}, err
	}
	if err := system.EnsureDir(filepath.Dir(certPath), 0o755); err != nil {
		return CertInfo{}, err
	}
	if err := system.EnsureDir(filepath.Dir(keyPath), 0o755); err != nil {
		return CertInfo{}, err
	}
	origKey, origKeyErr := os.ReadFile(keyPath)
	if err := system.WriteFileAtomic(keyPath, keyPEM, 0o600); err != nil {
		return CertInfo{}, err
	}
	if err := system.WriteFileAtomic(certPath, certPEM, 0o644); err != nil {
		if origKeyErr == nil {
			_ = system.WriteFileAtomic(keyPath, origKey, 0o600)
		} else if errors.Is(origKeyErr, os.ErrNotExist) {
			_ = os.Remove(keyPath)
		}
		return CertInfo{}, err
	}
	return info, nil
}
