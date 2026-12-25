// Command chrome-cookie reads the cookies of one site from Chrome on macOS and
// writes them as a cookie header to ~/.config/go-<site>/cookie.txt.
package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/pbkdf2"
	"crypto/sha1"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	_ "modernc.org/sqlite"
)

// sites maps each cookie domain to the cookies that a signed-in session needs.
var sites = map[string][]string{
	"educative.io":   {"flask-auth", "flask-session", "magicbox-auth"},
	"bytebytego.com": nil,
}

// decrypt reads a "v10" value: AES-128-CBC. Chrome 130 and later add the SHA-256 of the host before the text.
func decrypt(host string, value, key []byte) (string, error) {
	data, ok := bytes.CutPrefix(value, []byte("v10"))
	if !ok {
		return string(value), nil
	}
	if len(data) == 0 || len(data)%aes.BlockSize != 0 {
		return "", errors.New("a cookie has an invalid length")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", err
	}
	plain := make([]byte, len(data))
	cipher.NewCBCDecrypter(block, bytes.Repeat([]byte(" "), aes.BlockSize)).CryptBlocks(plain, data)
	pad := int(plain[len(plain)-1])
	if pad < 1 || pad > aes.BlockSize || !bytes.HasSuffix(plain, bytes.Repeat([]byte{byte(pad)}, pad)) {
		return "", errors.New("cannot decrypt a cookie: the Chrome key is wrong or the value is damaged")
	}
	sum := sha256.Sum256([]byte(host))
	return string(bytes.TrimPrefix(plain[:len(plain)-pad], sum[:])), nil
}

// header returns "name=value" pairs, sorted by name, and the names.
func header(database, site string, key []byte) (string, map[string]bool, error) {
	db, err := sql.Open("sqlite", database)
	if err != nil {
		return "", nil, err
	}
	defer db.Close()
	rows, err := db.Query(`SELECT host_key, name, encrypted_value FROM cookies
		WHERE host_key = ? OR host_key LIKE ? ORDER BY name`, site, "%."+site)
	if err != nil {
		return "", nil, err
	}
	defer rows.Close()
	names := map[string]bool{}
	var pairs []string
	for rows.Next() {
		var host, name string
		var value []byte
		if err := rows.Scan(&host, &name, &value); err != nil {
			return "", nil, err
		}
		text, err := decrypt(host, value, key)
		if err != nil {
			return "", nil, err
		}
		if text != "" && !names[name] {
			names[name] = true
			pairs = append(pairs, name+"="+text)
		}
	}
	return strings.Join(pairs, "; "), names, rows.Err()
}

func run(site string) error {
	required, ok := sites[site]
	if !ok {
		return errors.New("usage: chrome-cookie educative.io|bytebytego.com")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	password, err := exec.Command("security", "find-generic-password", "-s", "Chrome Safe Storage", "-w").Output()
	if err != nil {
		return errors.New("cannot read the Chrome Safe Storage key from the Keychain")
	}
	key, err := pbkdf2.Key(sha1.New, strings.TrimSpace(string(password)), []byte("saltysalt"), 1003, 16)
	if err != nil {
		return err
	}
	// Chrome locks its database, so read a copy.
	data, err := os.ReadFile(filepath.Join(home, "Library/Application Support/Google/Chrome/Default/Cookies"))
	if err != nil {
		return err
	}
	folder, err := os.MkdirTemp("", "chrome-cookie")
	if err != nil {
		return err
	}
	defer os.RemoveAll(folder)
	database := filepath.Join(folder, "cookies.db")
	if err := os.WriteFile(database, data, 0o600); err != nil {
		return err
	}
	cookies, names, err := header(database, site, key)
	if err != nil {
		return err
	}
	if len(names) == 0 {
		return fmt.Errorf("no %s cookies found", site)
	}
	for _, name := range required {
		if !names[name] {
			fmt.Fprintf(os.Stderr, "WARNING: the cookie %s is missing. Sign in to %s in Chrome.\n", name, site)
		}
	}
	file := filepath.Join(home, ".config", "go-"+strings.Split(site, ".")[0], "cookie.txt")
	if err := os.MkdirAll(filepath.Dir(file), 0o700); err != nil {
		return err
	}
	// The new file always has the mode 0600, and a reader never sees a part of it.
	next, err := os.CreateTemp(filepath.Dir(file), "cookie")
	if err != nil {
		return err
	}
	defer os.Remove(next.Name()) // Only after a failure is it still there.
	_, err = next.WriteString(cookies + "\n")
	if err := errors.Join(err, next.Close()); err != nil {
		return err
	}
	if err := os.Rename(next.Name(), file); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "Wrote %d cookies to %s\n", len(names), file)
	return nil
}

func main() {
	if err := run(strings.Join(os.Args[1:], " ")); err != nil {
		fmt.Fprintln(os.Stderr, "chrome-cookie:", err)
		os.Exit(1)
	}
}
