package config

import (
	"crypto/rand"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/EYH0602/rexfold/internal/rex"
)

const Version = 1

type Config struct {
	Version  int       `json:"version"`
	HostID   string    `json:"host_id"`
	Port     int       `json:"port"`
	Projects []Project `json:"projects"`
}

type Project struct {
	ID      string   `json:"id"`
	Name    string   `json:"name"`
	Sources []Source `json:"sources"`
}

type Source struct {
	Alias     string `json:"alias"`
	Address   string `json:"address"`
	SessionID string `json:"session_id"`
}

type SourceKey struct{ Address, SessionID string }

func (s Source) Key() SourceKey { return SourceKey{s.Address, s.SessionID} }
func (s SourceKey) ID() string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(s.Address+"\x00"+s.SessionID)))
}

func (c Config) Address() string { return net.JoinHostPort("127.0.0.1", strconv.Itoa(c.Port)) }

func NewID(prefix string) string {
	var b [16]byte
	rand.Read(b[:])
	b[6], b[8] = b[6]&0x0f|0x40, b[8]&0x3f|0x80
	return fmt.Sprintf("%s%x-%x-%x-%x-%x", prefix, b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}

var uuid = regexp.MustCompile(`^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$`)

func validSessionID(id string) bool {
	return strings.HasPrefix(id, "session:") && uuid.MatchString(strings.TrimPrefix(id, "session:"))
}

func UntrustedID(id, prefix string) bool {
	if !strings.HasPrefix(id, prefix) || len(id) <= len(prefix) || len(id) > 128 {
		return false
	}
	for _, r := range id[len(prefix):] {
		if !(r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || strings.ContainsRune("-_.:", r)) {
			return false
		}
	}
	return true
}

func ValidName(name string) bool {
	return name != "" && len(name) <= 160 && utf8.ValidString(name) && name == strings.TrimSpace(name) && !strings.ContainsFunc(name, unsafeRune)
}

func CleanLabel(s string) string {
	var b strings.Builder
	for _, r := range s {
		if unsafeRune(r) {
			continue
		}
		if b.Len()+utf8.RuneLen(r) > 192 {
			break
		}
		b.WriteRune(r)
	}
	return strings.TrimSpace(b.String())
}

func unsafeRune(r rune) bool {
	return unicode.IsControl(r) || unicode.In(r, unicode.Cf, unicode.Zl, unicode.Zp)
}

// CanonicalAddress accepts only explicit Rex origins or filesystem sockets,
// never credentials, query parameters, fragments, or an implicit local default.
func CanonicalAddress(raw string) (string, error) {
	if _, err := rex.ParseEndpoint(raw); err != nil {
		return "", err
	}
	u, _ := url.Parse(raw)
	switch u.Scheme {
	case "unix":
		p := filepath.Clean(u.Path)
		if p == "/" {
			return "", errors.New("Rex Unix address must name a socket")
		}
		return (&url.URL{Scheme: "unix", Path: p}).String(), nil
	case "http", "https":
		host, port := strings.ToLower(u.Hostname()), u.Port()
		if port != "" {
			n, _ := strconv.Atoi(port)
			if u.Scheme == "http" && n == 80 || u.Scheme == "https" && n == 443 {
				port = ""
			} else {
				port = strconv.Itoa(n)
			}
		}
		if port != "" {
			host = net.JoinHostPort(host, port)
		} else if strings.Contains(host, ":") {
			host = "[" + host + "]"
		}
		return u.Scheme + "://" + host, nil
	default:
		return "", errors.New("use a unix://, http://, or https:// Rex address")
	}
}

func (c *Config) Validate() error {
	if c.Version != Version {
		return fmt.Errorf("unsupported configuration version %d", c.Version)
	}
	if !uuid.MatchString(c.HostID) {
		return errors.New("host_id must be a lowercase UUID")
	}
	if c.Port < 1 || c.Port > 65535 {
		return errors.New("port must be between 1 and 65535")
	}
	if len(c.Projects) > 64 {
		return errors.New("at most 64 projects are supported")
	}
	all := map[SourceKey]bool{}
	ids, names := map[string]bool{}, map[string]bool{}
	for i := range c.Projects {
		p := &c.Projects[i]
		if len(p.Sources) == 0 || len(p.Sources) > 32 {
			return fmt.Errorf("project %d must have between 1 and 32 sources", i+1)
		}
		if !validSessionID(p.ID) || ids[p.ID] {
			return fmt.Errorf("project %d: invalid or duplicate project session ID", i+1)
		}
		if !ValidName(p.Name) || names[p.Name] {
			return fmt.Errorf("project %d: invalid or duplicate project name", i+1)
		}
		ids[p.ID], names[p.Name] = true, true
		aliases, keys := map[string]bool{}, map[SourceKey]bool{}
		for j := range p.Sources {
			s := &p.Sources[j]
			loc := fmt.Sprintf("project %q, source %d", p.Name, j+1)
			if !ValidName(s.Alias) || aliases[s.Alias] {
				return fmt.Errorf("%s: invalid or duplicate source alias", loc)
			}
			address, err := CanonicalAddress(s.Address)
			if err != nil {
				return fmt.Errorf("%s: %w", loc, err)
			}
			if address == "http://"+c.Address() {
				return fmt.Errorf("%s: RexFold cannot be its own source", loc)
			}
			s.Address = address
			if !validSessionID(s.SessionID) || keys[s.Key()] {
				return fmt.Errorf("%s: invalid session ID or duplicate source", loc)
			}
			aliases[s.Alias], keys[s.Key()] = true, true
			all[s.Key()] = true
		}
	}
	if len(all) > 128 {
		return errors.New("at most 128 distinct sources are supported")
	}
	return nil
}

func DefaultDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, "Library", "Application Support", "RexFold"), nil
}
