package main

import (
	"context"
	"path/filepath"
	"testing"

	"github.com/biswas-dev/learn/internal/config"
	"github.com/biswas-dev/learn/internal/store"
)

func TestSeedAdminNeedsPassword(t *testing.T) {
	db, err := store.NewSQLite(filepath.Join(t.TempDir(), "learn.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for want, password := range []string{"", "a-Long-password-1"} {
		if err := seedAdminIfEmpty(db, &config.Config{AdminEmail: "a@example.org", AdminPassword: password}); (err == nil) != (want == 1) {
			t.Fatalf("password %q: %v", password, err)
		}
		users, err := db.ListUsers(context.Background())
		if err != nil || len(users) != want {
			t.Fatalf("password %q: %d users, want %d (%v)", password, len(users), want, err)
		}
	}
}
