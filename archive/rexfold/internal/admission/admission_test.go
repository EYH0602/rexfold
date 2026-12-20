package admission

import "testing"

func TestExactClientSocketOwner(t *testing.T) {
	client := "127.0.0.1:51000->127.0.0.1:7350"
	const server = "p10\nu501\nf4\nn127.0.0.1:7350->127.0.0.1:51000\n"
	for _, tc := range []struct {
		name, output string
		allow        bool
	}{
		{"server descriptor alone", server, false},
		{"another user's client", server + "p20\nu502\nf3\nn" + client + "\n", false},
		{"another client on the same server", server + "p20\nu501\nf3\nn127.0.0.1:51001->127.0.0.1:7350\n", false},
		{"UID from earlier process", server + "p20\nf3\nn" + client + "\n", false},
		{"exact tuple on wrong descriptor", server + "p20\nu501\nn" + client + "\n", false},
		{"exact client side", server + "p20\nu501\nf3\nn" + client + "\n", true},
		{"conflicting records", server + "p20\nu501\nf3\nn" + client + "\np21\nu502\nf3\nn" + client + "\n", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := ownsSocket(tc.output, client, "501"); got != tc.allow {
				t.Fatalf("admission = %v, want %v", got, tc.allow)
			}
		})
	}
}
