package config

import "testing"

func TestIgnoredUDNAndDeterministicMAC(t *testing.T) {
	cfg := Default()
	cfg.IgnoredUDNs = []string{"2F712A20-B005-4CE7-BCB3-C19EE8D15D8C"}

	if !cfg.IsIgnoredUDN("2f712a20b0054ce7bcb3c19ee8d15d8c") {
		t.Fatal("expected normalized UDN match without hyphens")
	}
	if cfg.IsIgnoredUDN("00000000-0000-0000-0000-000000000000") {
		t.Fatal("unexpected match for unrelated UDN")
	}

	m1 := DeterministicMAC("2f712a20-b005-4ce7-bcb3-c19ee8d15d8c")
	m2 := DeterministicMAC("2F712A20B0054CE7BCB3C19EE8D15D8C")
	if m1 != m2 {
		t.Fatalf("MAC should be deterministic across UDN formatting: %s != %s", m1, m2)
	}
	if _, err := ParseMAC(m1); err != nil {
		t.Fatalf("generated MAC invalid: %v", err)
	}
}
