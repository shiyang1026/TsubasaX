package tlsutil

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/crypto/acme"

	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

const (
	DefaultRenewBefore = 30 * 24 * time.Hour
	acmeChallengePath  = "/.well-known/acme-challenge/"
)

type ACMEConfig struct {
	Domain         string
	Email          string
	Challenge      string
	DirectoryURL   string
	AccountKeyPath string
	CertPath       string
	KeyPath        string
	HTTPAddr       string
	TLSALPNAddr    string
	HTTPClient     *http.Client
	RenewBefore    time.Duration
}

func (c ACMEConfig) normalized() (ACMEConfig, error) {
	out := c
	out.Domain = strings.TrimSpace(out.Domain)
	out.Email = strings.TrimSpace(out.Email)
	out.Challenge = strings.ToLower(strings.TrimSpace(out.Challenge))
	if out.Domain == "" {
		return ACMEConfig{}, errors.New("acme domain must not be empty")
	}
	if out.Challenge == "" {
		out.Challenge = "http-01"
	}
	if out.Challenge != "http-01" && out.Challenge != "tls-alpn-01" {
		return ACMEConfig{}, fmt.Errorf("unsupported acme challenge %q", out.Challenge)
	}
	if out.DirectoryURL == "" {
		out.DirectoryURL = acme.LetsEncryptURL
	}
	if out.HTTPAddr == "" {
		out.HTTPAddr = ":80"
	}
	if out.TLSALPNAddr == "" {
		out.TLSALPNAddr = ":443"
	}
	if out.RenewBefore <= 0 {
		out.RenewBefore = DefaultRenewBefore
	}
	if out.AccountKeyPath == "" || out.CertPath == "" || out.KeyPath == "" {
		return ACMEConfig{}, errors.New("acme account key, cert, and key paths are required")
	}
	return out, nil
}

func CheckPortAvailable(addr string) error {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("port %s is unavailable (another process may be listening): %w", addr, err)
	}
	return ln.Close()
}

func NeedsRenewal(certPath, keyPath string, renewBefore time.Duration, now time.Time) (bool, CertInfo, error) {
	if renewBefore <= 0 {
		renewBefore = DefaultRenewBefore
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	info, err := InspectCertFile(certPath, keyPath, now)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return true, CertInfo{}, nil
		}
		return true, CertInfo{}, err
	}
	return info.NotAfter.Sub(now) <= renewBefore, info, nil
}

func ObtainACMECert(ctx context.Context, rawCfg ACMEConfig) (CertInfo, error) {
	cfg, err := rawCfg.normalized()
	if err != nil {
		return CertInfo{}, err
	}

	acctKey, err := loadOrCreateAccountKey(cfg.AccountKeyPath)
	if err != nil {
		return CertInfo{}, err
	}

	client := &acme.Client{
		Key:          acctKey,
		DirectoryURL: cfg.DirectoryURL,
		HTTPClient:   cfg.HTTPClient,
		UserAgent:    "tsubasax-node",
	}

	acct := &acme.Account{}
	if cfg.Email != "" {
		acct.Contact = []string{"mailto:" + cfg.Email}
	}
	if _, regErr := client.Register(ctx, acct, acme.AcceptTOS); regErr != nil && !errors.Is(regErr, acme.ErrAccountAlreadyExists) {
		return CertInfo{}, fmt.Errorf("register acme account: %w", regErr)
	}

	order, err := client.AuthorizeOrder(ctx, acme.DomainIDs(cfg.Domain))
	if err != nil {
		return CertInfo{}, fmt.Errorf("create acme order: %w", err)
	}

	if fErr := fulfillOrderAuthorizations(ctx, client, order, cfg); fErr != nil {
		return CertInfo{}, fErr
	}

	order, err = client.WaitOrder(ctx, order.URI)
	if err != nil {
		return CertInfo{}, fmt.Errorf("wait acme order: %w", err)
	}

	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return CertInfo{}, fmt.Errorf("generate certificate key: %w", err)
	}
	csrDER, err := x509.CreateCertificateRequest(rand.Reader, &x509.CertificateRequest{
		Subject:  pkix.Name{CommonName: cfg.Domain},
		DNSNames: []string{cfg.Domain},
	}, leafKey)
	if err != nil {
		return CertInfo{}, fmt.Errorf("create certificate signing request: %w", err)
	}

	derChain, _, err := client.CreateOrderCert(ctx, order.FinalizeURL, csrDER, true)
	if err != nil {
		return CertInfo{}, fmt.Errorf("finalize acme order: %w", err)
	}
	if len(derChain) == 0 {
		return CertInfo{}, errors.New("acme server returned empty certificate chain")
	}

	var certPEM []byte
	for _, der := range derChain {
		certPEM = append(certPEM, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})...)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(leafKey)
	if err != nil {
		return CertInfo{}, fmt.Errorf("marshal leaf private key: %w", err)
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})

	return WriteCertPairAtomic(cfg.CertPath, cfg.KeyPath, certPEM, keyPEM)
}

func fulfillOrderAuthorizations(ctx context.Context, client *acme.Client, order *acme.Order, cfg ACMEConfig) error {
	for _, authzURL := range order.AuthzURLs {
		authz, err := client.GetAuthorization(ctx, authzURL)
		if err != nil {
			return fmt.Errorf("get acme authorization: %w", err)
		}
		if authz.Status == acme.StatusValid {
			continue
		}
		var chal *acme.Challenge
		for _, c := range authz.Challenges {
			if c.Type == cfg.Challenge {
				chal = c
				break
			}
		}
		if chal == nil {
			return fmt.Errorf("acme server did not offer %s challenge for %s", cfg.Challenge, cfg.Domain)
		}

		stopSolver, err := startChallengeSolver(ctx, client, chal, cfg)
		if err != nil {
			return err
		}
		if _, err := client.Accept(ctx, chal); err != nil {
			stopSolver()
			return fmt.Errorf("accept %s challenge: %w", cfg.Challenge, err)
		}
		_, waitErr := client.WaitAuthorization(ctx, authz.URI)
		stopSolver()
		if waitErr != nil {
			return fmt.Errorf("wait %s authorization: %w", cfg.Challenge, waitErr)
		}
	}
	return nil
}

func startChallengeSolver(ctx context.Context, client *acme.Client, chal *acme.Challenge, cfg ACMEConfig) (func(), error) {
	switch cfg.Challenge {
	case "http-01":
		keyAuth, err := client.HTTP01ChallengeResponse(chal.Token)
		if err != nil {
			return nil, fmt.Errorf("build http-01 response: %w", err)
		}
		ln, err := net.Listen("tcp", cfg.HTTPAddr)
		if err != nil {
			return nil, fmt.Errorf("listen http-01 on %s (check port occupancy): %w", cfg.HTTPAddr, err)
		}
		expectedPath := acmeChallengePath + chal.Token
		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != expectedPath {
				http.NotFound(w, r)
				return
			}
			if r.Method != http.MethodGet && r.Method != http.MethodHead {
				w.WriteHeader(http.StatusMethodNotAllowed)
				return
			}
			w.Header().Set("Content-Type", "application/octet-stream")
			_, _ = w.Write([]byte(keyAuth))
		})
		srv := &http.Server{
			Handler:           handler,
			ReadHeaderTimeout: 10 * time.Second,
		}
		done := make(chan struct{})
		go func() {
			defer close(done)
			_ = srv.Serve(ln)
		}()
		return func() {
			shutCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
			defer cancel()
			_ = srv.Shutdown(shutCtx)
			<-done
		}, nil

	case "tls-alpn-01":
		cert, err := client.TLSALPN01ChallengeCert(chal.Token, cfg.Domain)
		if err != nil {
			return nil, fmt.Errorf("build tls-alpn-01 cert: %w", err)
		}
		tlsConf := &tls.Config{
			MinVersion:   tls.VersionTLS12,
			Certificates: []tls.Certificate{cert},
			NextProtos:   []string{acme.ALPNProto},
		}
		ln, err := tls.Listen("tcp", cfg.TLSALPNAddr, tlsConf)
		if err != nil {
			return nil, fmt.Errorf("listen tls-alpn-01 on %s (check port occupancy): %w", cfg.TLSALPNAddr, err)
		}
		done := make(chan struct{})
		go func() {
			defer close(done)
			for {
				conn, accErr := ln.Accept()
				if accErr != nil {
					return
				}
				go func(c net.Conn) {
					defer c.Close()
					_ = c.SetDeadline(time.Now().Add(5 * time.Second))
					if tc, ok := c.(*tls.Conn); ok {
						_ = tc.Handshake()
					}
				}(conn)
			}
		}()
		return func() {
			_ = ln.Close()
			<-done
		}, nil

	default:
		return nil, fmt.Errorf("unsupported challenge %q", cfg.Challenge)
	}
}

func loadOrCreateAccountKey(path string) (crypto.Signer, error) {
	if data, err := os.ReadFile(path); err == nil {
		block, _ := pem.Decode(data)
		if block == nil {
			return nil, fmt.Errorf("invalid PEM account key in %s", path)
		}
		key, parseErr := x509.ParsePKCS8PrivateKey(block.Bytes)
		if parseErr != nil {
			ecKey, ecErr := x509.ParseECPrivateKey(block.Bytes)
			if ecErr != nil {
				return nil, fmt.Errorf("parse acme account key %s: %w", path, parseErr)
			}
			return ecKey, nil
		}
		signer, ok := key.(crypto.Signer)
		if !ok {
			return nil, fmt.Errorf("acme account key %s is not a signer", path)
		}
		return signer, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("read acme account key %s: %w", path, err)
	}

	if err := system.EnsureDir(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("generate acme account key: %w", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		return nil, fmt.Errorf("marshal acme account key: %w", err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	if err := system.WriteFileAtomic(path, pemBytes, 0o600); err != nil {
		return nil, err
	}
	return priv, nil
}
