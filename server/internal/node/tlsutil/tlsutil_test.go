package tlsutil_test

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"golang.org/x/crypto/acme"

	"github.com/shiyang1026/TsubasaX/server/internal/node/tlsutil"
)

func TestGenerateAndInspectSelfSignedCert(t *testing.T) {
	dir := t.TempDir()
	certPath := filepath.Join(dir, "fullchain.pem")
	keyPath := filepath.Join(dir, "privkey.pem")

	certPEM, keyPEM, info, err := tlsutil.GenerateSelfSigned("node.tsubasax.local", "203.0.113.10", 365*24*time.Hour)
	require.NoError(t, err)
	assert.True(t, info.SelfSigned)
	assert.Len(t, info.SHA256Pin, 64)
	block, _ := pem.Decode(certPEM)
	require.NotNil(t, block)
	leaf, err := x509.ParseCertificate(block.Bytes)
	require.NoError(t, err)
	spkiDER, err := x509.MarshalPKIXPublicKey(leaf.PublicKey)
	require.NoError(t, err)
	wantSPKIPin := sha256.Sum256(spkiDER)
	assert.Equal(t, hex.EncodeToString(wantSPKIPin[:]), info.SHA256Pin)
	assert.Contains(t, info.DNSNames, "node.tsubasax.local")
	assert.Contains(t, info.IPAddresses, "203.0.113.10")
	assert.Greater(t, info.DaysRemaining, 360.0)

	written, err := tlsutil.WriteCertPairAtomic(certPath, keyPath, certPEM, keyPEM)
	require.NoError(t, err)
	assert.Equal(t, info.SHA256Pin, written.SHA256Pin)

	inspected, err := tlsutil.InspectCertFile(certPath, keyPath, time.Now().UTC())
	require.NoError(t, err)
	assert.Equal(t, info.SHA256Pin, inspected.SHA256Pin)

	needsRenew, _, err := tlsutil.NeedsRenewal(certPath, keyPath, 30*24*time.Hour, time.Now().UTC())
	require.NoError(t, err)
	assert.False(t, needsRenew)

	needsRenewNearExpiry, _, err := tlsutil.NeedsRenewal(certPath, keyPath, 30*24*time.Hour, info.NotAfter.Add(-10*24*time.Hour))
	require.NoError(t, err)
	assert.True(t, needsRenewNearExpiry)

	// Mismatched keypair must be rejected before overwriting.
	_, otherKey, _, err := tlsutil.GenerateSelfSigned("other.local", "", 24*time.Hour)
	require.NoError(t, err)
	_, err = tlsutil.WriteCertPairAtomic(certPath, keyPath, certPEM, otherKey)
	require.Error(t, err)
}

func TestCheckPortAvailableDetectsOccupiedPort(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	defer ln.Close()

	require.Error(t, tlsutil.CheckPortAvailable(ln.Addr().String()))
}

func TestObtainACMECertHTTP01AndTLSALPN01(t *testing.T) {
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Mock ACME CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	require.NoError(t, err)
	caCert, err := x509.ParseCertificate(caDER)
	require.NoError(t, err)

	runMockACME := func(t *testing.T, challengeType, verifyAddr string) *httptest.Server {
		t.Helper()
		const token = "mock-challenge-token-123"
		var certPEM []byte

		var srv *httptest.Server
		srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Replay-Nonce", "test-nonce-1")
			switch r.URL.Path {
			case "/dir":
				_ = json.NewEncoder(w).Encode(map[string]string{
					"newNonce":   srv.URL + "/nonce",
					"newAccount": srv.URL + "/acct",
					"newOrder":   srv.URL + "/order",
				})
			case "/nonce":
				w.WriteHeader(http.StatusOK)
			case "/acct":
				w.Header().Set("Location", srv.URL+"/acct/1")
				w.WriteHeader(http.StatusCreated)
				_ = json.NewEncoder(w).Encode(map[string]string{"status": "valid"})
			case "/order":
				w.Header().Set("Location", srv.URL+"/order/1")
				w.WriteHeader(http.StatusCreated)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status":         "pending",
					"authorizations": []string{srv.URL + "/authz/1"},
					"finalize":       srv.URL + "/finalize/1",
				})
			case "/authz/1":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status":     "pending",
					"identifier": map[string]string{"type": "dns", "value": "edge.test.example"},
					"challenges": []map[string]any{
						{
							"type":   challengeType,
							"url":    srv.URL + "/chal/1",
							"token":  token,
							"status": "pending",
						},
					},
				})
			case "/chal/1":
				// Verify the live challenge solver actually responds before marking valid.
				if challengeType == "http-01" {
					resp, gerr := http.Get("http://" + verifyAddr + "/.well-known/acme-challenge/" + token)
					if gerr != nil {
						http.Error(w, gerr.Error(), http.StatusBadRequest)
						return
					}
					body, _ := io.ReadAll(resp.Body)
					_ = resp.Body.Close()
					if resp.StatusCode != http.StatusOK || len(body) == 0 {
						http.Error(w, "invalid http-01 response", http.StatusBadRequest)
						return
					}
				} else {
					conn, derr := tls.Dial("tcp", verifyAddr, &tls.Config{
						ServerName:         "edge.test.example",
						InsecureSkipVerify: true,
						NextProtos:         []string{acme.ALPNProto},
					})
					if derr != nil {
						http.Error(w, derr.Error(), http.StatusBadRequest)
						return
					}
					_ = conn.Close()
				}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"type":   challengeType,
					"url":    srv.URL + "/chal/1",
					"token":  token,
					"status": "valid",
				})
			case "/order/1":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status":      "ready",
					"finalize":    srv.URL + "/finalize/1",
					"certificate": srv.URL + "/cert/1",
				})
			case "/finalize/1":
				var jws struct {
					Payload string `json:"payload"`
				}
				_ = json.NewDecoder(r.Body).Decode(&jws)
				rawPayload, _ := base64.RawURLEncoding.DecodeString(jws.Payload)
				var req struct {
					CSR string `json:"csr"`
				}
				_ = json.Unmarshal(rawPayload, &req)
				csrDER, _ := base64.RawURLEncoding.DecodeString(req.CSR)
				csr, _ := x509.ParseCertificateRequest(csrDER)

				leafTmpl := &x509.Certificate{
					SerialNumber: big.NewInt(2),
					Subject:      csr.Subject,
					DNSNames:     csr.DNSNames,
					NotBefore:    time.Now().Add(-time.Minute),
					NotAfter:     time.Now().Add(90 * 24 * time.Hour),
					KeyUsage:     x509.KeyUsageDigitalSignature,
					ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
				}
				leafDER, _ := x509.CreateCertificate(rand.Reader, leafTmpl, caCert, csr.PublicKey, caKey)
				certPEM = append(
					pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}),
					pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})...,
				)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status":      "valid",
					"certificate": srv.URL + "/cert/1",
				})
			case "/cert/1":
				w.Header().Set("Content-Type", "application/pem-certificate-chain")
				_, _ = w.Write(certPEM)
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		// Update authz to return valid once challenge succeeded.
		t.Cleanup(srv.Close)
		return srv
	}

	reserveAddr := func(t *testing.T) string {
		t.Helper()
		ln, lerr := net.Listen("tcp", "127.0.0.1:0")
		require.NoError(t, lerr)
		addr := ln.Addr().String()
		require.NoError(t, ln.Close())
		return addr
	}

	for _, chal := range []string{"http-01", "tls-alpn-01"} {
		t.Run(chal, func(t *testing.T) {
			addr := reserveAddr(t)
			var authzValid bool
			mock := runMockACME(t, chal, addr)
			origHandler := mock.Config.Handler
			mock.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/chal/1" {
					origHandler.ServeHTTP(w, r)
					authzValid = true
					return
				}
				if r.URL.Path == "/authz/1" && authzValid {
					w.Header().Set("Replay-Nonce", "test-nonce-2")
					_ = json.NewEncoder(w).Encode(map[string]any{
						"status":     "valid",
						"identifier": map[string]string{"type": "dns", "value": "edge.test.example"},
					})
					return
				}
				origHandler.ServeHTTP(w, r)
			})

			dir := t.TempDir()
			cfg := tlsutil.ACMEConfig{
				Domain:         "edge.test.example",
				Email:          "ops@example.com",
				Challenge:      chal,
				DirectoryURL:   mock.URL + "/dir",
				AccountKeyPath: filepath.Join(dir, "acme", "account.key"),
				CertPath:       filepath.Join(dir, "tls", "fullchain.pem"),
				KeyPath:        filepath.Join(dir, "tls", "privkey.pem"),
				HTTPAddr:       addr,
				TLSALPNAddr:    addr,
				HTTPClient:     mock.Client(),
			}

			info, err := tlsutil.ObtainACMECert(context.Background(), cfg)
			require.NoError(t, err)
			assert.False(t, info.SelfSigned)
			assert.Equal(t, "edge.test.example", info.Subject)
			assert.Contains(t, info.DNSNames, "edge.test.example")
			assert.Len(t, info.SHA256Pin, 64)
			assert.Greater(t, info.DaysRemaining, 85.0)
			assert.Equal(t, "Mock ACME CA", info.Issuer)
		})
	}
}
