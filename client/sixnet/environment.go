package sixnet

import "github.com/sho/6net/client/internal/tsnode"

// SettleEnvironment makes the environment of the whole process the one a node in
// interface mode is to run in, and answers the names of the variables it dropped.
// PATH is the system's directories, as UseSystemPath has it, LC_ALL is C, and of
// the rest there are the variables KeptVariables names for p and those named in
// own, with the values they had. `6net` calls it for its own daemon.
//
// In interface mode the node runs the system's commands as root, and they are
// given all of the process's environment. So a program whose Client has Interface
// set, or that gives sixnet/join or sixnet/egress an Env with it, calls this once,
// with the product it runs the node with:
//
//	dropped := sixnet.SettleEnvironment(client.Product)
//
// It takes the place of UseSystemPath, which sets the PATH and nothing else.
//
// What own holds are exact names, and not the beginnings of names. An empty one
// names nothing. PATH and LC_ALL are as above whether they are in own or not. A
// variable that the library itself reads from here on need not be in own.
//
// The environment is the process's, and nothing puts it back:
//
//   - Everything the program starts from then on inherits it. A child of the
//     program's own has no HOME, TMPDIR, LANG, XDG_* or SSH_* and no credentials of
//     a cloud's unless own names them, or the program gives that child an
//     environment itself (exec.Cmd.Env).
//   - There is a moment during the call at which there is no environment at all.
//     Call it before the program has anything else running that reads one, and
//     before it runs any node.
//   - Read what is for one use before the call. A program that joins with
//     join.ReadEnv(os.LookupEnv) calls that first, or its enrollment is gone.
//     Do not name those variables in own: the system's commands would be given
//     the key.
//   - sixnet/state.New where it is given no directory, and DefaultDir, read
//     SIXNET_STATE_DIR, XDG_CONFIG_HOME and HOME. Afterwards they may answer another
//     directory, and without HOME one under the working directory. Name the
//     directory, or call them first.
//
// The engine's own variables (TS_*) are dropped as any other, and the engine is
// told, since it has read most of them by the time a program begins. A few it
// reads for good as it is loaded. Those change what it logs and keeps for
// debugging, and the debugging words it sends the control plane.
//
// What it answers is sorted, and is names and never values. The locale's (LANG,
// LANGUAGE, LC_*) are dropped and not named. Nothing is logged: where the names
// are said is the program's to choose, and a name may be anything the process was
// started with, so write it quoted (%q).
func SettleEnvironment(p ProductConfig, own ...string) (dropped []string) {
	return tsnode.SettleEnvironment(p, own...)
}

// KeptVariables are the names of all the variables SettleEnvironment keeps for a
// program with product p beside its own, sorted:
//
//   - the proxy for the connections to the control plane and the relays
//     (HTTP_PROXY, HTTPS_PROXY, NO_PROXY, ALL_PROXY, and the same in small
//     letters);
//   - where the certificates it trusts are (SSL_CERT_FILE, SSL_CERT_DIR);
//   - the time zone of its log (TZ);
//   - Go's own (GODEBUG, GOGC, GOMAXPROCS, GOMEMLIMIT, GOTRACEBACK);
//   - the port egress.RunProxy serves on where it is given no address
//     (OVERLAY_PROXY_PORT);
//   - what systemd and launchd set for every service (USER, INVOCATION_ID,
//     JOURNAL_STREAM, SYSTEMD_EXEC_PID, MEMORY_PRESSURE_WATCH,
//     MEMORY_PRESSURE_WRITE, XPC_SERVICE_NAME, XPC_FLAGS);
//   - the one p.NetDebugEnv names, which the node reads as it starts. For a
//     zero p that is the default product's.
//
// PATH and LC_ALL are not among them: SettleEnvironment sets those. The slice is
// the caller's.
func KeptVariables(p ProductConfig) []string { return tsnode.KeptVariables(p) }
