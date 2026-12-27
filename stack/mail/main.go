// Command mailsink is the mail server of the stack: it takes the mail the
// accounts service sends and keeps it in a directory, so that the harness can
// open a sign-in link the way a person opens one from their inbox.
//
// The accounts service will only send over TLS to a server whose certificate
// it can verify, and has no setting that turns that off. So this makes its
// own authority and a certificate for localhost at each start, and writes the
// authority's certificate to a file. stack/run starts the accounts service
// with that file as the one authority it trusts (Erlang's
// `-public_key cacerts_path`), which is a setting of the run's own process
// and touches no trust store of the machine.
//
// It is not part of 6net and is good for nothing else: it accepts every
// message, relays none, and keeps only the last one to each address.
package main

import (
	"bufio"
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"mime"
	"mime/multipart"
	"mime/quotedprintable"
	"net"
	"net/mail"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func main() {
	var listen, authority, dir string
	flag.StringVar(&listen, "listen", "", "address to take mail on, TLS from the first byte")
	flag.StringVar(&authority, "authority", "", "file to write this run's certificate authority to")
	flag.StringVar(&dir, "dir", "", "directory to keep the last mail to each address in")
	flag.Parse()
	if listen == "" || authority == "" || dir == "" {
		log.Fatal("mailsink: need --listen, --authority and --dir")
	}

	certificate, pemBytes, err := certify()
	if err != nil {
		log.Fatalf("mailsink: %v", err)
	}
	if err := os.WriteFile(authority, pemBytes, 0o600); err != nil {
		log.Fatalf("mailsink: %v", err)
	}

	listener, err := tls.Listen("tcp", listen, &tls.Config{
		Certificates: []tls.Certificate{certificate},
		MinVersion:   tls.VersionTLS12,
	})
	if err != nil {
		log.Fatalf("mailsink: %v", err)
	}
	log.Printf("mailsink: taking mail on %s", listen)

	for {
		conn, err := listener.Accept()
		if err != nil {
			log.Fatalf("mailsink: %v", err)
		}
		go serve(conn, dir)
	}
}

// certify makes an authority and, signed by it, a certificate for localhost.
func certify() (tls.Certificate, []byte, error) {
	now := time.Now()

	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	ca := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "6net stack mail authority"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	if err != nil {
		return tls.Certificate{}, nil, err
	}

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	leaf := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: "localhost"},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames:     []string{"localhost"},
		IPAddresses:  []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	der, err := x509.CreateCertificate(rand.Reader, leaf, ca, &key.PublicKey, caKey)
	if err != nil {
		return tls.Certificate{}, nil, err
	}

	return tls.Certificate{Certificate: [][]byte{der, caDER}, PrivateKey: key},
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), nil
}

// serve speaks as much SMTP as a client needs to hand one message over.
func serve(conn net.Conn, dir string) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(time.Minute))

	in := bufio.NewReader(conn)
	say := func(line string) { fmt.Fprintf(conn, "%s\r\n", line) }
	say("220 localhost ESMTP 6net stack")

	var to []string
	for {
		line, err := in.ReadString('\n')
		if err != nil {
			return
		}
		verb := strings.ToUpper(strings.TrimSpace(line))

		switch {
		case strings.HasPrefix(verb, "EHLO"), strings.HasPrefix(verb, "HELO"):
			fmt.Fprint(conn, "250-localhost\r\n250 8BITMIME\r\n")
		case strings.HasPrefix(verb, "MAIL FROM:"):
			to = nil
			say("250 OK")
		case strings.HasPrefix(verb, "RCPT TO:"):
			address := strings.TrimSpace(line[len("RCPT TO:"):])
			if i := strings.IndexByte(address, '>'); i >= 0 {
				address = address[:i]
			}
			to = append(to, strings.ToLower(strings.TrimPrefix(address, "<")))
			say("250 OK")
		case verb == "DATA":
			say("354 go on")
			message, err := data(in)
			if err != nil {
				return
			}
			if err := keep(dir, to, message); err != nil {
				log.Printf("mailsink: %v", err)
				say("451 not kept")
				continue
			}
			say("250 OK")
		case verb == "RSET", verb == "NOOP":
			say("250 OK")
		case verb == "QUIT":
			say("221 bye")
			return
		default:
			say("502 not here")
		}
	}
}

// data reads a message up to the line that is one dot.
func data(in *bufio.Reader) ([]byte, error) {
	var message bytes.Buffer
	for {
		line, err := in.ReadString('\n')
		if err != nil {
			return nil, err
		}
		if line == ".\r\n" || line == ".\n" {
			return message.Bytes(), nil
		}
		message.WriteString(strings.TrimPrefix(line, "."))
	}
}

// keep writes the message's text, decoded, to a file named for each address
// it was sent to. Nothing is logged of it: it holds a sign-in link.
func keep(dir string, to []string, message []byte) error {
	parsed, err := mail.ReadMessage(bytes.NewReader(message))
	if err != nil {
		return err
	}
	text, err := plain(parsed.Header.Get("Content-Type"), parsed.Header.Get("Content-Transfer-Encoding"), parsed.Body)
	if err != nil {
		return err
	}

	for _, address := range to {
		name := strings.Map(func(r rune) rune {
			if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || strings.ContainsRune("@.-_+", r) {
				return r
			}
			return '_'
		}, address)
		if strings.Trim(name, ".") == "" {
			continue
		}

		// Written whole and then named, so a reader never sees half of it.
		whole := filepath.Join(dir, name)
		if err := os.WriteFile(whole+".part", text, 0o600); err != nil {
			return err
		}
		if err := os.Rename(whole+".part", whole); err != nil {
			return err
		}
	}
	log.Printf("mailsink: kept a mail of %d bytes for %d address(es)", len(message), len(to))
	return nil
}

// plain is the message's text: its body, or its first text/plain part.
func plain(contentType, encoding string, body io.Reader) ([]byte, error) {
	kind, params, err := mime.ParseMediaType(contentType)
	if err == nil && strings.HasPrefix(kind, "multipart/") {
		parts := multipart.NewReader(body, params["boundary"])
		for {
			part, err := parts.NextPart()
			if err != nil {
				return nil, fmt.Errorf("a mail with no text in it: %w", err)
			}
			text, err := plain(part.Header.Get("Content-Type"), part.Header.Get("Content-Transfer-Encoding"), part)
			if err == nil && text != nil {
				return text, nil
			}
		}
	}
	if err == nil && kind != "text/plain" {
		return nil, nil
	}

	switch strings.ToLower(strings.TrimSpace(encoding)) {
	case "quoted-printable":
		body = quotedprintable.NewReader(body)
	case "base64":
		body = base64.NewDecoder(base64.StdEncoding, body)
	}
	return io.ReadAll(body)
}
