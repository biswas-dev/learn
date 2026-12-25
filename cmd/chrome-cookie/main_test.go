package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"database/sql"
	"path/filepath"
	"strings"
	"testing"
)

var key = []byte("0123456789abcdef")

func encrypt(t *testing.T, text string) []byte {
	t.Helper()
	plain := []byte(strings.Repeat("x", 32) + text)
	pad := aes.BlockSize - len(plain)%aes.BlockSize
	plain = append(plain, bytes.Repeat([]byte{byte(pad)}, pad)...)
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	cipher.NewCBCEncrypter(block, bytes.Repeat([]byte(" "), aes.BlockSize)).CryptBlocks(plain, plain)
	return append([]byte("v10"), plain...)
}

func TestHeaderHasOnlyTheCookiesOfTheSite(t *testing.T) {
	file := filepath.Join(t.TempDir(), "cookies.db")
	db, err := sql.Open("sqlite", file)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec("CREATE TABLE cookies (host_key TEXT, name TEXT, encrypted_value BLOB)"); err != nil {
		t.Fatal(err)
	}
	for _, row := range [][3]string{
		{".educative.io", "session", "a value of more than sixteen bytes"},
		{"www.educative.io", "auth", "short"},
		{".example.com", "other", "private"},
	} {
		if _, err := db.Exec("INSERT INTO cookies VALUES (?, ?, ?)", row[0], row[1], encrypt(t, row[2])); err != nil {
			t.Fatal(err)
		}
	}
	db.Close()
	got, names, err := header(file, "educative.io", key)
	if want := "auth=short; session=a value of more than sixteen bytes"; err != nil || got != want || len(names) != 2 {
		t.Fatalf("header = %q, %v, %v", got, names, err)
	}
}

func TestDecryptAcceptsPlainTextAndRefusesADamagedValue(t *testing.T) {
	if got, err := decrypt([]byte("plain"), key); got != "plain" || err != nil {
		t.Fatal(got, err)
	}
	for _, value := range []string{"v10", "v10short"} {
		if _, err := decrypt([]byte(value), key); err == nil {
			t.Fatal("no error for", value)
		}
	}
}
