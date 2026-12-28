package systemdtest

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// unit is the unit ../testdata/systemd252/record.sh wrote for a recording,
// with the lines it was given for its [Service] section.
func unit(service string) string {
	return "[Unit]\nDescription=6net connector (io.6net.connector)\nAfter=network-online.target NetworkManager.service systemd-resolved.service\nWants=network-online.target\n\n" +
		"[Service]\nType=simple\n" + service +
		"ExecStopPost=/usr/local/bin/6net cleanup --interface\nRestart=on-failure\nRestartPreventExitStatus=2 3 4 5\nRestartSec=2\nNoNewPrivileges=true\nPrivateTmp=true\nProtectSystem=true\n\n" +
		"[Install]\nWantedBy=multi-user.target\n"
}

// What this package answers for a unit is, to the byte, what systemd 252
// answered for the same unit when it was asked.
func TestAsWrittenAnswersAsSystemd252Did(t *testing.T) {
	const name = "6net-connector.service"
	properties := []string{"LoadState", "FragmentPath", "Names", "DropInPaths", "NeedDaemonReload", "ExecStart", "BindPaths", "BindReadOnlyPaths", "RootDirectory", "RootImage", "MountImages", "TemporaryFileSystem", "ExtensionImages", "ExtensionDirectories", "DynamicUser", "PAMName", "InaccessiblePaths", "PrivateTmp", "ProtectHome", "PrivateDevices", "ProtectKernelModules", "LogNamespace"}
	for recording, files := range map[string]map[string]string{
		"as-written":         {name: unit("ExecStart=/usr/local/bin/6net serve --state-dir /var/lib/6net --interface\n")},
		"space-in-directory": {name: unit("ExecStart=/usr/local/bin/6net serve --state-dir \"/var/lib/6 net\" --interface\n")},
		"dollar-and-percent": {name: unit("ExecStart=/usr/local/bin/6net serve --state-dir /var/lib/$$HOME/%%h --interface\n")},
		"dropin-harmless": {
			name:                    unit("ExecStart=/usr/local/bin/6net serve --state-dir /var/lib/6net --interface\n"),
			name + ".d/limits.conf": "[Service]\nLimitNOFILE=4096\n",
		},
		"two-commands": {name: unit("ExecStart=/usr/local/bin/6net serve --state-dir /var/lib/6net --interface\nExecStart=/usr/local/bin/6net serve --state-dir /b --interface\n")},
		"execstart-also-in-unit-section": {name: strings.Replace(unit("ExecStart=/usr/local/bin/6net serve --state-dir /var/lib/6net --interface\n"),
			"Wants=network-online.target\n", "Wants=network-online.target\nExecStart=/usr/local/bin/6net serve --state-dir /b --interface\n", 1)},
		"not-installed": {},
	} {
		t.Run(recording, func(t *testing.T) {
			want, err := os.ReadFile(filepath.Join("..", "testdata", "systemd252", recording+".show"))
			if err != nil {
				t.Fatal(err)
			}
			root := t.TempDir()
			for path, text := range files {
				path = filepath.Join(root, "etc/systemd/system", path)
				if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			got, err := AsWritten(root)(name, properties)
			if err != nil {
				t.Fatal(err)
			}
			// The recording was made on a machine whose root is /.
			if got = strings.ReplaceAll(got, root+"/", "/"); got != string(want) {
				t.Fatalf("answered\n%s\nand systemd 252 answered\n%s", got, want)
			}
		})
	}
}

// Only what was asked for is answered, as systemctl does.
func TestOnlyThePropertiesAskedForAreShown(t *testing.T) {
	got := Answer{Unit: "x.service", LoadState: "not-found"}.Show([]string{"LoadState", "FragmentPath"})
	if got != "LoadState=not-found\nFragmentPath=\n" {
		t.Fatalf("shown %q", got)
	}
}
