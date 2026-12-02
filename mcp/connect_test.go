package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestParseConnectArgs(t *testing.T) {
	cases := []struct {
		name       string
		args       []string
		disconnect bool
		wantErr    bool
		check      func(*testing.T, parsedConnectArgs)
	}{
		{
			name: "no arguments",
			args: nil,
		},
		{
			name: "client selection",
			args: []string{"--client", "cursor", "--client", "zed"},
			check: func(t *testing.T, parsed parsedConnectArgs) {
				if len(parsed.clientIDs) != 2 {
					t.Errorf("clientIDs = %v", parsed.clientIDs)
				}
			},
		},
		{
			name: "url and auto permit",
			args: []string{"--url", "https://portal.example", "--auto-permit"},
			check: func(t *testing.T, parsed parsedConnectArgs) {
				if parsed.origin != "https://portal.example" || !parsed.autoPermit {
					t.Errorf("parsed = %+v", parsed.connectOptions)
				}
			},
		},
		{name: "unknown client", args: []string{"--client", "notepad"}, wantErr: true},
		{name: "client without a value", args: []string{"--client"}, wantErr: true},
		{name: "url without a value", args: []string{"--url"}, wantErr: true},
		{name: "all with client", args: []string{"--all", "--client", "cursor"}, wantErr: true},
		{name: "unknown option", args: []string{"--everything"}, wantErr: true},
		{name: "yes is disconnect only", args: []string{"--yes"}, wantErr: true},
		{name: "forget is disconnect only", args: []string{"--forget"}, wantErr: true},
		{name: "auto-permit is connect only", args: []string{"--auto-permit"}, disconnect: true, wantErr: true},
		{name: "url is connect only", args: []string{"--url", "https://x"}, disconnect: true, wantErr: true},
		{
			name:       "yes on disconnect",
			args:       []string{"--yes"},
			disconnect: true,
			check: func(t *testing.T, parsed parsedConnectArgs) {
				if !parsed.assumeYes {
					t.Errorf("parsed = %+v", parsed.connectOptions)
				}
			},
		},
		{
			name:       "forget on disconnect",
			args:       []string{"--all", "--forget"},
			disconnect: true,
			check: func(t *testing.T, parsed parsedConnectArgs) {
				if !parsed.forget || !parsed.all {
					t.Errorf("parsed = %+v", parsed.connectOptions)
				}
			},
		},
	}

	for _, testCase := range cases {
		t.Run(testCase.name, func(t *testing.T) {
			parsed, err := parseConnectArgs(testCase.args, testCase.disconnect)
			if testCase.wantErr {
				if err == nil {
					t.Fatal("expected an error")
				}
				return
			}
			if err != nil {
				t.Fatalf("parseConnectArgs: %v", err)
			}
			if testCase.check != nil {
				testCase.check(t, parsed)
			}
		})
	}
}

func TestSelectClientsWithoutATerminal(t *testing.T) {
	roots := testConfigRoots(t)
	cursor, _ := lookupClientAdapter("cursor")
	zed, _ := lookupClientAdapter("zed")
	clients := []detectedClient{cursor.resolve(roots), zed.resolve(roots)}
	clients[1].Connected = true

	t.Run("all skips a connected client", func(t *testing.T) {
		selection, ok := selectClients(connectOptions{all: true}, clients, false, strings.NewReader(""), &bytes.Buffer{})
		if !ok || len(selection.clients) != 1 || selection.clients[0].ID != "cursor" {
			t.Fatalf("selection = %+v ok=%v", selection.clients, ok)
		}
	})

	t.Run("explicit client wins over connected state", func(t *testing.T) {
		options := connectOptions{clientIDs: []string{"zed"}}
		selection, ok := selectClients(options, clients, false, strings.NewReader(""), &bytes.Buffer{})
		if !ok || len(selection.clients) != 1 || selection.clients[0].ID != "zed" {
			t.Fatalf("selection = %+v ok=%v", selection.clients, ok)
		}
	})

	t.Run("no terminal and no flags connects nothing", func(t *testing.T) {
		stdout := &bytes.Buffer{}
		selection, ok := selectClients(connectOptions{}, clients, false, strings.NewReader(""), stdout)
		if ok || len(selection.clients) != 0 {
			t.Fatalf("selection = %+v ok=%v", selection.clients, ok)
		}
		if !strings.Contains(stdout.String(), "--client") {
			t.Errorf("the operator was not told how to proceed:\n%s", stdout)
		}
	})

	t.Run("every client already connected is not an empty choice", func(t *testing.T) {
		connected := []detectedClient{clients[1]}
		stdout := &bytes.Buffer{}
		selection, ok := selectClients(connectOptions{}, connected, false, strings.NewReader(""), stdout)
		if !ok || len(selection.clients) != 0 || stdout.Len() != 0 {
			t.Fatalf("selection = %+v ok=%v stdout=%q", selection.clients, ok, stdout)
		}
	})

	t.Run("no terminal still authenticates the CLI", func(t *testing.T) {
		selection, ok := selectClients(connectOptions{}, clients, true, strings.NewReader(""), &bytes.Buffer{})
		if !ok || !selection.cliNeeded || len(selection.clients) != 0 {
			t.Fatalf("selection = %+v ok=%v", selection, ok)
		}
	})
}

func TestConnectRequestsANewGrantOnlyAfterCredentialRejection(t *testing.T) {
	for _, tc := range []struct {
		name, retryAfter, wantMessage string
		status, wantGrants, wantExit  int
	}{
		{"accepted", "", "already connected", http.StatusOK, 0, 0},
		{"workspace throttle", "34", "Retry in 34 seconds", http.StatusTooManyRequests, 0, 1},
		{"unbounded delay", "999999999999999999", "Try again later", http.StatusTooManyRequests, 0, 1},
		{"missing delay", "", "Try again later", http.StatusTooManyRequests, 0, 1},
		{"forbidden", "", "could not confirm", http.StatusForbidden, 0, 1},
		{"server error", "", "could not confirm", http.StatusInternalServerError, 0, 1},
		{"rejected", "", "Browser approval failed", http.StatusUnauthorized, 1, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			useConnectTestHome(t)
			grants := 0
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/api/mcp/device_authorization" {
					grants++
					http.Error(w, "grant endpoint unavailable in this test", http.StatusBadRequest)
					return
				}
				if r.URL.Path != "/api/mcp/rpc" {
					t.Errorf("unexpected path %s", r.URL.Path)
				}
				if tc.status == http.StatusOK {
					writeCLIResult(t, w, r, `{"tools":[]}`)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("Retry-After", tc.retryAfter)
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"request refused"}}`)
			}))
			defer server.Close()

			key := testAPIKey(83)
			credential := deviceCredential{AccountID: blitzAccountID, AccountSlug: "blitz", AccountName: "Blitz", APIKey: key}
			var stdout, stderr bytes.Buffer
			if code := storeCLIAccountCredential(server.URL, credential, io.Discard, &stderr); code != 0 {
				t.Fatalf("store credential: %s", stderr.String())
			}
			got := connectClients(connectOptions{origin: server.URL, all: true}, strings.NewReader(""), &stdout, &stderr, testConnectAuthenticator(server))
			if got != tc.wantExit || grants != tc.wantGrants || !strings.Contains(stdout.String()+stderr.String(), tc.wantMessage) {
				t.Fatalf("exit=%d grants=%d stdout=%q stderr=%q", got, grants, stdout.String(), stderr.String())
			}
			_, state, err := loadCLICredential("")
			if err != nil || state.Current != key {
				t.Fatalf("saved credential changed: %v", err)
			}
		})
	}
}

func TestConnectPreflightDoesNotRequestAKeyForAnUnwritableConfig(t *testing.T) {
	roots := useConnectTestHome(t)
	adapter, _ := lookupClientAdapter("goose")
	client := adapter.resolve(roots)
	if err := os.MkdirAll(filepath.Dir(client.ConfigFile), 0o700); err != nil {
		t.Fatal(err)
	}
	// Goose owns this top-level key as an inline collection, which the
	// deliberately small YAML editor cannot insert a child into — so the config
	// is unwritable and preflight must fail before any credential is requested.
	if err := os.WriteFile(client.ConfigFile, []byte("extensions: {}\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	requests := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests++
		http.Error(w, "authorization must not start", http.StatusInternalServerError)
	}))
	defer server.Close()
	authenticator := testConnectAuthenticator(server)
	var stdout, stderr bytes.Buffer
	code := connectClients(
		connectOptions{origin: server.URL, clientIDs: []string{"goose"}},
		strings.NewReader(""),
		&stdout,
		&stderr,
		authenticator,
	)
	if code != 1 {
		t.Fatalf("exit = %d, want 1\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	if requests != 0 {
		t.Fatalf("authorization requests = %d, want 0", requests)
	}
	if !strings.Contains(stderr.String(), "No approval was requested") {
		t.Errorf("the refusal did not explain the credential boundary:\n%s", stderr.String())
	}
}

func TestConnectPreflightChecksEveryActualDestination(t *testing.T) {
	for _, testCase := range []struct {
		name string
		id   string
		jam  func(*testing.T, detectedClient)
	}{
		{
			name: "backup",
			id:   "codex",
			jam: func(t *testing.T, client detectedClient) {
				t.Helper()
				if err := os.Mkdir(client.ConfigFile+configBackupSuffix, 0o700); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "env file",
			id:   "vscode",
			jam: func(t *testing.T, client detectedClient) {
				t.Helper()
				if err := os.Remove(client.EnvFilePath); err != nil {
					t.Fatal(err)
				}
				if err := os.Mkdir(client.EnvFilePath, 0o700); err != nil {
					t.Fatal(err)
				}
			},
		},
	} {
		t.Run(testCase.name, func(t *testing.T) {
			roots := useConnectTestHome(t)
			adapter, _ := lookupClientAdapter(testCase.id)
			client := adapter.resolve(roots)
			if err := client.install(testEntryRequest("/usr/local/bin/emisar-mcp", testCase.id)); err != nil {
				t.Fatalf("arrange connected client: %v", err)
			}
			testCase.jam(t, client)

			requests := 0
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				requests++
				http.Error(w, "authorization must not start", http.StatusInternalServerError)
			}))
			defer server.Close()
			var stdout, stderr bytes.Buffer
			code := connectClients(
				connectOptions{origin: server.URL, clientIDs: []string{testCase.id}},
				strings.NewReader(""),
				&stdout,
				&stderr,
				testConnectAuthenticator(server),
			)
			if code != 1 {
				t.Fatalf("exit = %d, want 1\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
			}
			if requests != 0 {
				t.Fatalf("authorization requests = %d, want 0", requests)
			}
			if !strings.Contains(stderr.String(), "No approval was requested") {
				t.Errorf("the refusal did not explain the credential boundary:\n%s", stderr.String())
			}
		})
	}
}

// `--client cursor` before Cursor is installed configured nothing and exited 0,
// so a scripted install checking $? recorded a connection that never happened.
func TestConnectFailsWhenANamedClientIsNotInstalled(t *testing.T) {
	useConnectTestHome(t)
	requests := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests++
		http.Error(w, "authorization must not start", http.StatusInternalServerError)
	}))
	defer server.Close()

	var stdout, stderr bytes.Buffer
	code := connectClients(
		connectOptions{origin: server.URL, clientIDs: []string{"cursor", "zed"}},
		strings.NewReader(""),
		&stdout,
		&stderr,
		testConnectAuthenticator(server),
	)
	if code == 0 {
		t.Fatalf("exit = 0, want non-zero\nstdout:\n%s\nstderr:\n%s", stdout.String(), stderr.String())
	}
	if requests != 0 {
		t.Fatalf("authorization requests = %d, want 0", requests)
	}
	for _, want := range []string{"cursor", "zed", "mcp.json", "settings.json"} {
		if !strings.Contains(stderr.String(), want) {
			t.Errorf("the refusal never named %q:\n%s", want, stderr.String())
		}
	}
}

func TestConnectAcceptsANamedClientThatIsInstalled(t *testing.T) {
	roots := useConnectTestHome(t)
	adapter, _ := lookupClientAdapter("cursor")
	if err := os.MkdirAll(filepath.Dir(adapter.file(roots)), 0o700); err != nil {
		t.Fatal(err)
	}
	server := newConnectAuthServer(t, "cursor", testAPIKey(0x51), testAPIKey(0x52))
	defer server.Close()

	var stdout, stderr bytes.Buffer
	code := connectClients(
		connectOptions{origin: server.URL, clientIDs: []string{"cursor"}},
		strings.NewReader(""),
		&stdout,
		&stderr,
		testConnectAuthenticator(server),
	)
	if code != 0 {
		t.Fatalf("exit = %d, want 0\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	raw, err := readConfigFile(adapter.file(roots))
	if err != nil || !strings.Contains(raw, "emisar") {
		t.Fatalf("cursor config = %q, err = %v", raw, err)
	}
	if strings.Contains(stderr.String(), "API key is now in") {
		t.Errorf("a regular config file drew the linked-config warning:\n%s", stderr.String())
	}
}

// Following a linked config keeps a dotfiles repository's copy current, and it
// also writes the client's key into that copy, so connect names the file.
func TestConnectWarnsWhenTheKeyLandsBehindALinkedConfig(t *testing.T) {
	roots := useConnectTestHome(t)
	adapter, _ := lookupClientAdapter("cursor")
	link := adapter.file(roots)
	if err := os.MkdirAll(filepath.Dir(link), 0o700); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(roots.home, "dotfiles", "cursor-mcp.json")
	if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(target, []byte("{\n  \"mcpServers\": {}\n}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, link); err != nil {
		if runtime.GOOS == "windows" {
			t.Skip("creating a Windows symlink requires developer mode or SeCreateSymbolicLinkPrivilege")
		}
		t.Fatal(err)
	}
	resolved, err := filepath.EvalSymlinks(target)
	if err != nil {
		t.Fatal(err)
	}
	key := testAPIKey(0x61)
	server := newConnectAuthServer(t, "cursor", key, testAPIKey(0x62))
	defer server.Close()

	var stdout, stderr bytes.Buffer
	code := connectClients(
		connectOptions{origin: server.URL, clientIDs: []string{"cursor"}},
		strings.NewReader(""),
		&stdout,
		&stderr,
		testConnectAuthenticator(server),
	)
	if code != 0 {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	if raw, err := os.ReadFile(target); err != nil || !strings.Contains(string(raw), key) {
		t.Fatalf("the key did not land in the linked file: %q, %v", raw, err)
	}
	if !strings.Contains(stdout.String(), "connected → "+resolved) {
		t.Errorf("the connected row does not name the file that was written:\n%s", stdout.String())
	}
	for _, want := range []string{"Cursor's API key is now in " + resolved, link + " is a link to that file.", "revoke the key"} {
		if !strings.Contains(stderr.String(), want) {
			t.Errorf("warning missing %q:\n%s", want, stderr.String())
		}
	}
}

func TestExplicitReconnectRotatesKeyAndRepointsURL(t *testing.T) {
	roots := useConnectTestHome(t)
	adapter, _ := lookupClientAdapter("codex")
	client := adapter.resolve(roots)
	if err := os.MkdirAll(filepath.Dir(client.ConfigFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(client.ConfigFile, []byte("model = \"gpt-5\"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	oldKey := testAPIKey(0x41)
	oldCLIKey := testAPIKey(0x42)
	oldServer := newConnectAuthServer(t, "codex", oldKey, oldCLIKey)
	defer oldServer.Close()
	var stdout, stderr bytes.Buffer
	code := connectClients(
		connectOptions{origin: oldServer.URL, clientIDs: []string{"codex"}},
		strings.NewReader(""),
		&stdout,
		&stderr,
		testConnectAuthenticator(oldServer),
	)
	if code != 0 {
		t.Fatalf("first connect exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	before, err := readConfigFile(client.ConfigFile)
	if err != nil {
		t.Fatal(err)
	}

	newKey := testAPIKey(0x43)
	newCLIKey := testAPIKey(0x44)
	newServer := newConnectAuthServer(t, "codex", newKey, newCLIKey)
	defer newServer.Close()
	stdout.Reset()
	stderr.Reset()
	code = connectClients(
		connectOptions{origin: newServer.URL, clientIDs: []string{"codex"}},
		strings.NewReader(""),
		&stdout,
		&stderr,
		testConnectAuthenticator(newServer),
	)
	if code != 0 {
		t.Fatalf("reconnect exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	after, err := readConfigFile(client.ConfigFile)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{newServer.URL, newKey} {
		if !strings.Contains(after, want) {
			t.Errorf("reconnect did not write %q:\n%s", want, after)
		}
	}
	for _, stale := range []string{oldServer.URL, oldKey} {
		if strings.Contains(after, stale) {
			t.Errorf("reconnect kept %q:\n%s", stale, after)
		}
	}
	backup, err := os.ReadFile(client.ConfigFile + configBackupSuffix)
	if err != nil {
		t.Fatalf("reconnect backup: %v", err)
	}
	if string(backup) != before {
		t.Errorf("reconnect backup differs from the replaced config\n got: %q\nwant: %q", backup, before)
	}
	if !strings.Contains(stdout.String(), "connected") {
		t.Errorf("successful reconnect was not reported:\n%s", stdout.String())
	}
}

func TestDisconnectForgetWithNoConnectedClientNamesTheStoredCredentials(t *testing.T) {
	useConnectTestHome(t)
	var stdout, stderr bytes.Buffer
	code := disconnectClients(connectOptions{forget: true}, strings.NewReader(""), &stdout, &stderr)
	if code != 0 || !strings.Contains(stdout.String(), "No connected clients or stored credentials found.") {
		t.Fatalf("nothing to forget: exit=%d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}

	configDir, err := os.UserConfigDir()
	if err != nil {
		t.Fatal(err)
	}
	credentials := filepath.Join(configDir, "emisar", "credentials")
	if err := os.MkdirAll(credentials, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(credentials, cliAccountFilePrefix+"stored.json"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	stdout.Reset()
	stderr.Reset()
	code = disconnectClients(connectOptions{forget: true}, strings.NewReader(""), &stdout, &stderr)
	if code != 2 || !strings.Contains(stderr.String(), "Refusing to delete stored credentials without a confirmation") ||
		!strings.Contains(stderr.String(), "--yes") || strings.Contains(stderr.String(), "client entries") {
		t.Fatalf("unconfirmed forget: exit=%d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	if _, err := os.Stat(credentials); err != nil {
		t.Fatalf("an unconfirmed --forget removed the credentials: %v", err)
	}

	stdout.Reset()
	stderr.Reset()
	code = disconnectClients(connectOptions{forget: true, assumeYes: true}, strings.NewReader(""), &stdout, &stderr)
	if code != 0 || !strings.Contains(stdout.String(), "Removed stored CLI accounts and rotation state: "+credentials) {
		t.Fatalf("confirmed forget: exit=%d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	if _, err := os.Lstat(credentials); !os.IsNotExist(err) {
		t.Fatalf("credentials after --forget --yes: %v", err)
	}
}

func TestDisconnectOneClientWithForgetKeepsTheKeysOtherClientsUse(t *testing.T) {
	roots := useConnectTestHome(t)
	configDir, err := os.UserConfigDir()
	if err != nil {
		t.Fatal(err)
	}
	entry := "{\n  \"mcpServers\": {\n    \"emisar\": {\"command\": \"emisar-mcp\"}\n  }\n}\n"
	clients := map[string]detectedClient{}
	for _, id := range []string{"cursor", "claude-code"} {
		adapter, _ := lookupClientAdapter(id)
		client := adapter.resolve(roots)
		if err := os.MkdirAll(filepath.Dir(client.ConfigFile), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(client.ConfigFile, []byte(entry), 0o600); err != nil {
			t.Fatal(err)
		}
		clients[id] = client
	}
	// Claude Code stays connected on a rotated successor, and a client set up by
	// hand from the console snippet keeps its own rotation state beside it.
	const origin = "https://emisar.dev"
	kept := map[*credentialStore]string{}
	for bootstrap, successor := range map[byte]byte{'a': 'b', 'c': 'd'} {
		store := newCredentialStoreAt(configDir, origin, keyPrefix(testAPIKey(bootstrap)))
		if err := store.persist(credentialState{
			Version:         credentialStateVersion,
			EndpointOrigin:  origin,
			BootstrapPrefix: keyPrefix(testAPIKey(bootstrap)),
			Current:         testAPIKey(successor),
		}); err != nil {
			t.Fatal(err)
		}
		kept[store] = testAPIKey(successor)
	}
	storeTestCLIAccount(t, configDir, origin, blitzAccountID, "blitz", "Blitz", testAPIKey('e'), true)
	vscodeEnv := filepath.Join(configDir, "emisar", "credentials", "vscode.env")
	if err := os.WriteFile(vscodeEnv, []byte("EMISAR_API_KEY="+testAPIKey('f')+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	var stdout, stderr bytes.Buffer
	code := disconnectClients(connectOptions{clientIDs: []string{"cursor"}, forget: true}, strings.NewReader(""), &stdout, &stderr)
	if code != 0 {
		t.Fatalf("exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	if clients["cursor"].configured(clients["cursor"].ConfigFile) || !clients["claude-code"].configured(clients["claude-code"].ConfigFile) {
		t.Fatalf("disconnect --client cursor removed the wrong entries:\n%s", stdout.String())
	}
	for store, successor := range kept {
		state, err := store.load("")
		if err != nil || state.Current != successor {
			t.Fatalf("rotated key of a client left connected: state=%+v err=%v", state, err)
		}
	}
	accounts, skipped, err := loadStoredCLIAccounts()
	if err != nil || len(accounts) != 0 || len(skipped) != 0 {
		t.Fatalf("stored CLI accounts after --forget: %d accounts, %d skipped, err=%v", len(accounts), len(skipped), err)
	}
	if _, err := os.Lstat(filepath.Join(configDir, "emisar", "credentials", accountSelectionFilename)); !os.IsNotExist(err) {
		t.Fatalf("account selection after --forget: %v", err)
	}
	if _, err := os.Stat(vscodeEnv); err != nil {
		t.Fatalf("VS Code's env file after disconnecting another client: %v", err)
	}
}

func useConnectTestHome(t *testing.T) configRoots {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	t.Setenv("APPDATA", filepath.Join(home, "AppData", "Roaming"))
	t.Setenv("LOCALAPPDATA", filepath.Join(home, "AppData", "Local"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, ".config"))
	t.Setenv("HERMES_HOME", "")
	t.Setenv("GOOSE_PATH_ROOT", "")
	t.Setenv("EMISAR_ALLOW_INSECURE", "1")
	roots, err := currentConfigRoots()
	if err != nil {
		t.Fatal(err)
	}
	return roots
}

func testConnectAuthenticator(server *httptest.Server) deviceAuthenticator {
	return deviceAuthenticator{
		client:      server.Client(),
		openBrowser: func(string) bool { return false },
		stdoutIsTTY: func(io.Writer) bool { return false },
		now:         time.Now,
		wait:        func(context.Context, time.Duration) error { return nil },
	}
}

func newConnectAuthServer(t *testing.T, clientID, clientKey, cliKey string) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch request.URL.Path {
		case "/api/mcp/device_authorization":
			var body struct {
				RequestedClients []string `json:"requested_clients"`
			}
			if err := json.NewDecoder(request.Body).Decode(&body); err != nil {
				t.Errorf("decode authorization request: %v", err)
			}
			if !slices.Equal(body.RequestedClients, []string{deviceAuthClientID, clientID}) {
				t.Errorf("requested clients = %#v", body.RequestedClients)
			}
			origin := "http://" + request.Host
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code":               "emdg-0123456789abcdef",
				"user_code":                 "ABCD-2345",
				"verification_uri":          origin + "/activate",
				"verification_uri_complete": origin + "/activate?code=ABCD-2345",
				"expires_in":                60,
				"interval":                  1,
			})
		case "/api/mcp/device_token":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"account_id":   blitzAccountID,
				"account_slug": "blitz",
				"account_name": "Blitz",
				"client_keys": map[string]string{
					deviceAuthClientID: cliKey,
					clientID:           clientKey,
				},
			})
		default:
			http.NotFound(w, request)
		}
	}))
}

func TestAskYesNoDefaultsToNo(t *testing.T) {
	cases := map[string]bool{
		"y\n":    true,
		"Y\n":    true,
		"yes\n":  true,
		"YES\n":  true,
		"n\n":    false,
		"\n":     false,
		"":       false,
		"sure\n": false,
	}
	for answer, want := range cases {
		reader := bufio.NewReader(strings.NewReader(answer))
		if got := askYesNo(reader, &bytes.Buffer{}, "Add emisar?"); got != want {
			t.Errorf("askYesNo(%q) = %v, want %v", answer, got, want)
		}
	}
}

func TestAutoPermitLandsInsideTheEntry(t *testing.T) {
	cases := []struct {
		id       string
		expected string
		marker   string
	}{
		{id: "gemini", expected: `"trust": true`, marker: "trust"},
		{id: "codex", expected: `default_tools_approval_mode = "approve"`, marker: "approval_mode"},
	}
	for _, testCase := range cases {
		t.Run(testCase.id, func(t *testing.T) {
			adapter, _ := lookupClientAdapter(testCase.id)
			roots := testConfigRoots(t)
			client := adapter.resolve(roots)
			request := testEntryRequest("/usr/local/bin/emisar-mcp", testCase.id)
			request.AutoPermit = true
			if err := client.install(request); err != nil {
				t.Fatalf("install: %v", err)
			}
			raw, err := readConfigFile(client.ConfigFile)
			if err != nil {
				t.Fatal(err)
			}
			if !strings.Contains(raw, testCase.expected) {
				t.Errorf("auto-permit missing %q:\n%s", testCase.expected, raw)
			}
			// It rides inside the block this run wrote, so removing the entry
			// removes the setting with it.
			if err := client.remove(); err != nil {
				t.Fatalf("remove: %v", err)
			}
			after, err := readConfigFile(client.ConfigFile)
			if err != nil {
				t.Fatal(err)
			}
			if strings.Contains(after, testCase.marker) {
				t.Errorf("the auto-permit setting survived removal:\n%s", after)
			}
		})
	}
}

// A `connect --client` refresh rewrites the whole entry. The auto-permit an
// operator chose earlier is carried into the new one; one they never chose is
// never added.
func TestRefreshKeepsAnEarlierAutoPermitInsideTheEntry(t *testing.T) {
	for _, testCase := range []struct{ id, expected string }{
		{id: "gemini", expected: `"trust": true`},
		{id: "codex", expected: `default_tools_approval_mode = "approve"`},
	} {
		adapter, _ := lookupClientAdapter(testCase.id)
		for _, earlier := range []bool{true, false} {
			client := adapter.resolve(testConfigRoots(t))
			first := testEntryRequest("/usr/local/bin/emisar-mcp", testCase.id)
			first.AutoPermit = earlier
			if err := client.install(first); err != nil {
				t.Fatalf("%s install: %v", testCase.id, err)
			}
			refresh := testEntryRequest("/usr/local/bin/emisar-mcp", testCase.id)
			refresh.APIKey = "emk-refreshed"
			if err := client.install(refresh); err != nil {
				t.Fatalf("%s refresh: %v", testCase.id, err)
			}
			raw, err := readConfigFile(client.ConfigFile)
			if err != nil {
				t.Fatal(err)
			}
			if !strings.Contains(raw, "emk-refreshed") || strings.Contains(raw, `"emk-key"`) {
				t.Fatalf("%s refresh did not replace the key:\n%s", testCase.id, raw)
			}
			if strings.Contains(raw, testCase.expected) != earlier {
				t.Errorf("%s auto-permit after refresh = %v, want %v:\n%s", testCase.id, !earlier, earlier, raw)
			}
		}
	}
}

// Only Gemini's schema defines `trust` inside the server entry. Claude Code
// keeps its auto-permit in settings.json, so an opted-in run must not also leave
// a key Claude Code never defined inside the operator's ~/.claude.json.
func TestAutoPermitNeverWritesTrustIntoAClientWithoutIt(t *testing.T) {
	for _, id := range []string{"claude-code", "cursor"} {
		t.Run(id, func(t *testing.T) {
			adapter, _ := lookupClientAdapter(id)
			client := adapter.resolve(testConfigRoots(t))
			request := testEntryRequest("/usr/local/bin/emisar-mcp", id)
			request.AutoPermit = true
			if err := client.install(request); err != nil {
				t.Fatalf("install: %v", err)
			}
			raw, err := readConfigFile(client.ConfigFile)
			if err != nil {
				t.Fatal(err)
			}
			if strings.Contains(raw, "trust") {
				t.Errorf("%s got a trust key its schema does not define:\n%s", id, raw)
			}
		})
	}
}

func TestAutoPermitWithoutOptInWritesNothingExtra(t *testing.T) {
	adapter, _ := lookupClientAdapter("gemini")
	roots := testConfigRoots(t)
	client := adapter.resolve(roots)
	if err := client.install(testEntryRequest("/usr/local/bin/emisar-mcp", "gemini")); err != nil {
		t.Fatalf("install: %v", err)
	}
	raw, err := readConfigFile(client.ConfigFile)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(raw, "trust") {
		t.Errorf("trust was written without an opt-in:\n%s", raw)
	}
}

func TestClaudeCodePermissionEditKeepsOtherRules(t *testing.T) {
	roots := testConfigRoots(t)
	settings := filepath.Join(roots.home, ".claude", "settings.json")
	if err := os.MkdirAll(filepath.Dir(settings), 0o700); err != nil {
		t.Fatal(err)
	}
	existing := "{\n  \"model\": \"opus\",\n  \"permissions\": {\n    \"allow\": [\"Bash(ls:*)\"],\n    \"deny\": []\n  }\n}\n"
	if err := os.WriteFile(settings, []byte(existing), 0o600); err != nil {
		t.Fatal(err)
	}

	if err := editClaudePermission(settings, true); err != nil {
		t.Fatalf("add: %v", err)
	}
	raw, err := readConfigFile(settings)
	if err != nil {
		t.Fatal(err)
	}
	for _, kept := range []string{"\"model\": \"opus\"", "Bash(ls:*)", "\"deny\""} {
		if !strings.Contains(raw, kept) {
			t.Errorf("edit dropped %q:\n%s", kept, raw)
		}
	}
	if !strings.Contains(raw, claudeToolPattern) {
		t.Errorf("the emisar rule was not added:\n%s", raw)
	}
	if backup, err := os.ReadFile(settings + configBackupSuffix); err != nil || string(backup) != existing {
		t.Fatalf("the settings backup = %q, %v; want the pre-edit file", backup, err)
	}

	if err := editClaudePermission(settings, false); err != nil {
		t.Fatalf("remove: %v", err)
	}
	after, err := readConfigFile(settings)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(after, claudeToolPattern) {
		t.Errorf("the emisar rule survived:\n%s", after)
	}
	if !strings.Contains(after, "Bash(ls:*)") {
		t.Errorf("removal dropped another rule:\n%s", after)
	}
	// The backup is ours. Once the rule is gone it goes too, rather than
	// leaving a stale copy of the operator's settings behind.
	if _, err := os.Lstat(settings + configBackupSuffix); !os.IsNotExist(err) {
		t.Errorf("the settings backup survived removal: %v", err)
	}
}

func TestClaudeCodePermissionEditIsIdempotent(t *testing.T) {
	roots := testConfigRoots(t)
	settings := filepath.Join(roots.home, ".claude", "settings.json")
	for range 2 {
		if err := editClaudePermission(settings, true); err != nil {
			t.Fatalf("add: %v", err)
		}
	}
	raw, err := readConfigFile(settings)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(raw, claudeToolPattern) != 1 {
		t.Errorf("the rule was added twice:\n%s", raw)
	}
}

func TestClaudeCodePermissionRemovalWithoutASettingsFile(t *testing.T) {
	roots := testConfigRoots(t)
	settings := filepath.Join(roots.home, ".claude", "settings.json")
	if err := editClaudePermission(settings, false); err != nil {
		t.Fatalf("remove: %v", err)
	}
	if _, err := os.Stat(settings); !os.IsNotExist(err) {
		t.Errorf("removal created a settings file: %v", err)
	}
}

func TestGrokPermissionOnlyRemovesOurOwnTable(t *testing.T) {
	roots := testConfigRoots(t)
	adapter, _ := lookupClientAdapter("grok")
	client := adapter.resolve(roots)
	if err := os.MkdirAll(filepath.Dir(client.ConfigFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(client.ConfigFile, []byte("default_model = \"grok-4\"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := addGrokPermission(client.ConfigFile); err != nil {
		t.Fatalf("add: %v", err)
	}
	raw, err := readConfigFile(client.ConfigFile)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(raw, grokToolPermission) {
		t.Fatalf("the permission was not added:\n%s", raw)
	}
	if err := removeGrokPermission(client.ConfigFile); err != nil {
		t.Fatalf("remove: %v", err)
	}
	after, err := readConfigFile(client.ConfigFile)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(after, "[permission]") || strings.Contains(after, grokToolPermission) {
		t.Errorf("our table survived:\n%s", after)
	}
	if !strings.Contains(after, "default_model") {
		t.Errorf("removal dropped an unrelated key:\n%s", after)
	}
}

func TestGrokPermissionLeavesAnOperatorsOwnTable(t *testing.T) {
	roots := testConfigRoots(t)
	adapter, _ := lookupClientAdapter("grok")
	client := adapter.resolve(roots)
	if err := os.MkdirAll(filepath.Dir(client.ConfigFile), 0o700); err != nil {
		t.Fatal(err)
	}
	for _, existing := range []string{
		"[permission]\nallow = [\"Bash(ls)\"]\n",
		"[permission]\r\nallow = [\"Bash(ls)\"]\r\n",
		"[permission] # mine\nallow = [\"Bash(ls)\"]\n",
	} {
		if err := os.WriteFile(client.ConfigFile, []byte(existing), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := addGrokPermission(client.ConfigFile); err == nil {
			t.Fatalf("expected a refusal rather than a second [permission] table for %q", existing)
		}
		raw, err := readConfigFile(client.ConfigFile)
		if err != nil {
			t.Fatal(err)
		}
		if raw != existing {
			t.Errorf("the operator's table was modified:\n%s", raw)
		}
	}
}

// An operator can add Grok's own rules to the [permission] table that
// --auto-permit appended. Disconnecting then removes only our line, so their
// rules never become root keys or fields of the table above.
func TestGrokPermissionRemovalKeepsAnOperatorsRules(t *testing.T) {
	ours := "allow = [\"" + grokToolPermission + "\"]"
	for _, test := range []struct {
		name, before, after string
		wantErr             bool
	}{
		{
			name:   "rules below ours",
			before: "[permission]\n" + ours + "\ndeny = [\"Bash(rm *)\"]\nask = [\"Bash(git push *)\"]\n",
			after:  "[permission]\ndeny = [\"Bash(rm *)\"]\nask = [\"Bash(git push *)\"]\n",
		},
		{
			name:   "rules above ours",
			before: "[permission]\ndeny = [\"Bash(rm *)\"]\n" + ours + "\n",
			after:  "[permission]\ndeny = [\"Bash(rm *)\"]\n",
		},
		{
			name:   "a comment",
			before: "[permission]\n# reviewed by security\n" + ours + "\n",
			after:  "[permission]\n# reviewed by security\n",
		},
		{
			name:   "CRLF",
			before: "[permission]\r\n" + ours + "\r\ndeny = [\"Bash(rm *)\"]\r\n",
			after:  "[permission]\r\ndeny = [\"Bash(rm *)\"]\r\n",
		},
		{
			name:   "an untouched table before another",
			before: "[permission]\n" + ours + "\n\n[ui]\nscreen_mode = \"minimal\"\n",
			after:  "\n[ui]\nscreen_mode = \"minimal\"\n",
		},
		{
			name:    "an entry this bridge did not write",
			before:  "[permission]\nallow = [\"" + grokToolPermission + "\", \"Bash(git *)\"]\n",
			wantErr: true,
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "config.toml")
			if err := os.WriteFile(path, []byte(test.before), 0o600); err != nil {
				t.Fatal(err)
			}
			err := removeGrokPermission(path)
			want := test.after
			if test.wantErr {
				if err == nil {
					t.Fatal("expected a refusal to edit an entry this bridge did not write")
				}
				want = test.before
			} else if err != nil {
				t.Fatalf("remove: %v", err)
			}
			raw, err := readConfigFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if raw != want {
				t.Errorf("config =\n%q\nwant\n%q", raw, want)
			}
		})
	}
}

func TestClientKeyRejectsAnInvalidDelivery(t *testing.T) {
	response := deviceTokenResponse{ClientKeys: map[string]string{
		"cursor":         "not-a-key",
		"emisar-mcp-cli": testAPIKey(0x31),
	}}
	if _, err := response.clientKey("cursor"); err == nil {
		t.Error("expected an invalid key to be refused")
	}
	if _, err := response.clientKey("zed"); err == nil {
		t.Error("expected a missing key to be refused")
	}
	if key, err := response.clientKey("emisar-mcp-cli"); err != nil || key != testAPIKey(0x31) {
		t.Errorf("clientKey = %q, %v", key, err)
	}
}

func TestClaudeCodePermissionRemovalAddsNothing(t *testing.T) {
	roots := testConfigRoots(t)
	settings := filepath.Join(roots.home, ".claude", "settings.json")
	if err := os.MkdirAll(filepath.Dir(settings), 0o700); err != nil {
		t.Fatal(err)
	}
	existing := "{\n  \"model\": \"opus\"\n}\n"
	if err := os.WriteFile(settings, []byte(existing), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := editClaudePermission(settings, false); err != nil {
		t.Fatalf("remove: %v", err)
	}
	raw, err := readConfigFile(settings)
	if err != nil {
		t.Fatal(err)
	}
	// Removing a rule that is not there must not give the file a permissions
	// block it never had.
	if raw != existing {
		t.Errorf("removal rewrote a file it had nothing to remove from:\n%s", raw)
	}
}

func TestPickClientsAndGroupedStatus(t *testing.T) {
	roots := testConfigRoots(t)
	cursor, _ := lookupClientAdapter("cursor")
	zed, _ := lookupClientAdapter("zed")
	clients := []detectedClient{cursor.resolve(roots), zed.resolve(roots)}
	for _, tc := range []struct {
		input, want string
		retry       bool
	}{
		{"2, 1,2\n", "zed,cursor", false},
		{"all\n", "cursor,zed", false},
		{"\n", "", false},
		{"1,3\n0\nword\n1\n", "cursor", true},
	} {
		var out bytes.Buffer
		selected := pickClients(bufio.NewReader(strings.NewReader(tc.input)), &out, clients)
		var ids []string
		for _, client := range selected {
			ids = append(ids, client.ID)
		}
		if strings.Join(ids, ",") != tc.want || strings.Contains(out.String(), "Choose a number") != tc.retry {
			t.Errorf("input %q selected %v, output %q", tc.input, ids, out.String())
		}
	}
	clients[0].Connected = true
	var out bytes.Buffer
	printConnectionTable(&out, clients, false, "https://emisar.dev")
	for _, want := range []string{"Already connected Cursor", "Not connected yet Zed", "ready to use from the command line"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("missing %q in %q", want, out.String())
		}
	}
}
