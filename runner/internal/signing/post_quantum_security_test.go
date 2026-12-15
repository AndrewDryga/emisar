package signing

import (
	"crypto"
	"crypto/mldsa"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"math/big"
	"testing"
	"time"

	"github.com/andrewdryga/emisar/runner/internal/attest"
)

func TestPostQuantumDispatch(t *testing.T) {
	key := func() *mldsa.PrivateKey {
		t.Helper()
		k, err := mldsa.GenerateKey(mldsa.MLDSA65())
		if err != nil {
			t.Fatal(err)
		}
		return k
	}
	rootKey, issuerKey, leafKey := key(), key(), key()
	root, pem := mintCA(t, rootKey, "PQ root")
	legacyRoots, legacyCAKey, legacyCA := testCA(t)
	cas := append(legacyRoots, CAConfig{Name: "PQ", PEM: pem})
	v, err := NewVerifier(true, true, cas, time.Hour, testRunnerID, testOrigin, testGroup, testLabels(), NewMemoryNonceStore())
	if err != nil {
		t.Fatal(err)
	}
	v.now = func() time.Time { return mustParse(t, fixedNow) }
	intermediate := func(k crypto.Signer) (*x509.Certificate, string) {
		t.Helper()
		template := &x509.Certificate{SerialNumber: big.NewInt(4), Subject: pkix.Name{CommonName: "issuer"}, NotBefore: root.NotBefore, NotAfter: root.NotAfter, IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
		der, err := x509.CreateCertificate(rand.Reader, template, root, k.Public(), rootKey)
		if err != nil {
			t.Fatal(err)
		}
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			t.Fatal(err)
		}
		return cert, base64.StdEncoding.EncodeToString(der)
	}
	dispatch := testDispatch(t, "docker.restart", map[string]any{})
	makeProof := func(issuer *x509.Certificate, k crypto.Signer) *Attestation {
		chain := certWith(t, certChainOptions{issuer: issuer, issuerKey: k, leafPub: leafKey.Public()})
		return signedAttestation(t, leafKey, dispatch, []string{testRunnerRef(t)}, testNonce("pq"), fixedNow, chain)
	}
	requireCode := func(proof *Attestation, code string) {
		t.Helper()
		if d := v.Check(dispatch, proof); d.Allowed || d.Code != code {
			t.Fatalf("want %s, got %+v", code, d)
		}
	}
	requireCode(nil, "signature_required")
	classical := signedAttestation(t, testLeaf(t), dispatch, []string{testRunnerRef(t)}, testNonce("old"), fixedNow, validCert(t))
	requireCode(classical, "attestation_version")
	classical.Version = attest.PQVersion
	requireCode(classical, "attestation_version")
	requireCode(makeProof(legacyCA, legacyCAKey), attest.CodeCertUntrusted)
	mixed, mixedDER := intermediate(legacyCAKey)
	mixedProof := makeProof(mixed, legacyCAKey)
	mixedProof.CertChain = append(mixedProof.CertChain, mixedDER)
	requireCode(mixedProof, attest.CodeCertUntrusted)
	issuer, issuerDER := intermediate(issuerKey)
	proof := makeProof(issuer, issuerKey)
	proof.CertChain = append(proof.CertChain, issuerDER)
	altered := *proof
	altered.EvidenceSHA256 = attest.TextSHA256("changed")
	requireCode(&altered, "bad_signature")
	altered = *proof
	altered.ActionID = "other.action"
	requireCode(&altered, "intent_mismatch")
	if d := v.Check(dispatch, proof); !d.Allowed {
		t.Fatalf("valid ML-DSA path refused: %+v", d)
	}
	requireCode(proof, "replayed")
}
