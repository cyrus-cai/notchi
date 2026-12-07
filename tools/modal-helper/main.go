package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path"
	"strings"
	"sync"
	"time"

	modal "github.com/modal-labs/modal-client/go"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const (
	appName      = "notchi"
	sandboxName  = "notchi-machine"
	volumeName   = "notchi-home"
	homeDir      = "/data/home"
	defaultImage = "python:3.12-slim"
	proxyPort    = 8888
)

var defaultEncryptedPorts = []int{3000, 5173, 6080, 8000, 8080, proxyPort, 9222}

type errPayload struct {
	Code       string `json:"code"`
	Message    string `json:"message"`
	AuthFailed bool   `json:"authFailed,omitempty"`
	NotRunning bool   `json:"notRunning,omitempty"`
}

func writeJSON(v any) {
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(v)
}

func fail(code, msg string, authFailed, notRunning bool) {
	enc := json.NewEncoder(os.Stderr)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(errPayload{
		Code:       code,
		Message:    msg,
		AuthFailed: authFailed,
		NotRunning: notRunning,
	})
	os.Exit(1)
}

func failErr(err error) {
	if err == nil {
		return
	}
	msg := err.Error()
	lower := strings.ToLower(msg)
	code := "modal_error"
	authFailed := false
	notRunning := false

	if st, ok := status.FromError(err); ok {
		code = strings.ToLower(st.Code().String())
		if st.Code() == codes.Unauthenticated || st.Code() == codes.PermissionDenied {
			authFailed = true
		}
		if st.Code() == codes.NotFound || st.Code() == codes.FailedPrecondition {
			notRunning = true
		}
	}
	if strings.Contains(lower, "unauthenticated") ||
		strings.Contains(lower, "invalid token") ||
		strings.Contains(lower, "token_id") ||
		strings.Contains(lower, "token_secret") ||
		strings.Contains(lower, "missing modal token") ||
		strings.Contains(lower, "unauthorized") {
		authFailed = true
		code = "unauthenticated"
	}
	if strings.Contains(lower, "terminated") ||
		strings.Contains(lower, "not found") ||
		strings.Contains(lower, "not running") ||
		strings.Contains(lower, "already finished") {
		notRunning = true
	}

	fail(code, msg, authFailed, notRunning)
}

func newClient() (*modal.Client, error) {
	tokenID := strings.TrimSpace(os.Getenv("MODAL_TOKEN_ID"))
	tokenSecret := strings.TrimSpace(os.Getenv("MODAL_TOKEN_SECRET"))
	if tokenID != "" || tokenSecret != "" {
		if tokenID == "" || tokenSecret == "" {
			return nil, errors.New("missing MODAL_TOKEN_ID or MODAL_TOKEN_SECRET")
		}
		return modal.NewClientWithOptions(&modal.ClientParams{
			TokenID:     tokenID,
			TokenSecret: tokenSecret,
		})
	}
	return modal.NewClient()
}

func isRunning(ctx context.Context, sb *modal.Sandbox) bool {
	if sb == nil {
		return false
	}
	pollCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	exitCode, err := sb.Poll(pollCtx, nil)
	if err != nil {
		return false
	}
	return exitCode == nil
}

func ensureSandbox(ctx context.Context, mc *modal.Client, existingID string) (*modal.Sandbox, error) {
	if id := strings.TrimSpace(existingID); id != "" {
		if sb, err := mc.Sandboxes.FromID(ctx, id, nil); err == nil && isRunning(ctx, sb) {
			return sb, nil
		}
	}

	if sb, err := mc.Sandboxes.FromName(ctx, appName, sandboxName, nil); err == nil && isRunning(ctx, sb) {
		return sb, nil
	}

	app, err := mc.Apps.FromName(ctx, appName, &modal.AppFromNameParams{
		CreateIfMissing: true,
	})
	if err != nil {
		return nil, fmt.Errorf("lookup/create app: %w", err)
	}

	vol, err := mc.Volumes.FromName(ctx, volumeName, &modal.VolumeFromNameParams{
		CreateIfMissing: true,
	})
	if err != nil {
		return nil, fmt.Errorf("lookup/create volume: %w", err)
	}

	image := mc.Images.FromRegistry(defaultImage, nil)
	params := &modal.SandboxCreateParams{
		Name:           sandboxName,
		CPU:            2.0,
		MemoryMiB:      2048,
		Timeout:        24 * time.Hour,
		IdleTimeout:    30 * time.Minute,
		Workdir:        homeDir,
		Volumes:        map[string]*modal.Volume{homeDir: vol},
		EncryptedPorts: defaultEncryptedPorts,
		Env: map[string]string{
			"HOME":                      homeDir,
			"PIP_BREAK_SYSTEM_PACKAGES": "1",
		},
	}

	sb, err := mc.Sandboxes.Create(ctx, app, image, params)
	if err != nil {
		// Handle concurrent creation race or a lingering named sandbox.
		if existing, nameErr := mc.Sandboxes.FromName(ctx, appName, sandboxName, nil); nameErr == nil && isRunning(ctx, existing) {
			return existing, nil
		}
		// Retry without fixed name if a recently terminated name hasn't cleared yet.
		params.Name = ""
		sb, err = mc.Sandboxes.Create(ctx, app, image, params)
		if err != nil {
			return nil, fmt.Errorf("create sandbox: %w", err)
		}
	}

	if err := sb.WaitUntilReady(ctx, 2*time.Minute, nil); err != nil {
		return nil, fmt.Errorf("wait sandbox ready: %w", err)
	}
	return sb, nil
}

func cmdVerify() {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	mc, err := newClient()
	if err != nil {
		failErr(err)
	}
	defer mc.Close()

	app, err := mc.Apps.FromName(ctx, appName, &modal.AppFromNameParams{
		CreateIfMissing: true,
	})
	if err != nil {
		failErr(err)
	}
	writeJSON(map[string]any{
		"ok":    true,
		"appID": app.AppID,
	})
}

func cmdEnsure(args []string) {
	fs := flag.NewFlagSet("ensure", flag.ExitOnError)
	sandboxID := fs.String("sandbox-id", "", "Existing sandbox ID to reuse")
	_ = fs.Parse(args)

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()

	mc, err := newClient()
	if err != nil {
		failErr(err)
	}
	defer mc.Close()

	sb, err := ensureSandbox(ctx, mc, *sandboxID)
	if err != nil {
		failErr(err)
	}
	writeJSON(map[string]any{
		"sandboxID": sb.SandboxID,
	})
}

type execRequest struct {
	SandboxID  string            `json:"sandboxID"`
	Command    string            `json:"command"`
	Env        map[string]string `json:"env"`
	Cwd        string            `json:"cwd"`
	TimeoutSec float64           `json:"timeoutSec"`
}

func cmdExec() {
	raw, err := io.ReadAll(os.Stdin)
	if err != nil {
		fail("bad_input", "failed reading stdin: "+err.Error(), false, false)
	}
	var req execRequest
	if err := json.Unmarshal(raw, &req); err != nil {
		fail("bad_input", "invalid JSON request: "+err.Error(), false, false)
	}
	if strings.TrimSpace(req.SandboxID) == "" {
		fail("bad_input", "missing sandboxID", false, true)
	}
	if req.TimeoutSec <= 0 {
		req.TimeoutSec = 120
	}

	timeout := time.Duration(req.TimeoutSec * float64(time.Second))
	ctx, cancel := context.WithTimeout(context.Background(), timeout+30*time.Second)
	defer cancel()

	mc, err := newClient()
	if err != nil {
		failErr(err)
	}
	defer mc.Close()

	sb, err := mc.Sandboxes.FromID(ctx, req.SandboxID, nil)
	if err != nil {
		failErr(err)
	}

	env := map[string]string{
		"HOME":                      homeDir,
		"PIP_BREAK_SYSTEM_PACKAGES": "1",
	}
	for k, v := range req.Env {
		env[k] = v
	}

	workdir := req.Cwd
	if strings.TrimSpace(workdir) == "" {
		workdir = homeDir
	}

	p, err := sb.Exec(ctx, []string{"bash", "-lc", req.Command}, &modal.SandboxExecParams{
		Workdir: workdir,
		Env:     env,
		Timeout: timeout,
	})
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			writeJSON(map[string]any{
				"output":   "",
				"exitCode": -1,
				"timedOut": true,
			})
			return
		}
		failErr(err)
	}

	var stdoutBuf, stderrBuf bytes.Buffer
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		if p.Stdout != nil {
			_, _ = io.Copy(&stdoutBuf, p.Stdout)
		}
	}()
	go func() {
		defer wg.Done()
		if p.Stderr != nil {
			_, _ = io.Copy(&stderrBuf, p.Stderr)
		}
	}()

	exitCode, waitErr := p.Wait(ctx, nil)
	wg.Wait()

	output := stdoutBuf.String()
	if stderrBuf.Len() > 0 {
		if len(output) > 0 && !strings.HasSuffix(output, "\n") {
			output += "\n"
		}
		output += stderrBuf.String()
	}

	if waitErr != nil {
		if errors.Is(waitErr, context.DeadlineExceeded) || strings.Contains(strings.ToLower(waitErr.Error()), "timeout") {
			writeJSON(map[string]any{
				"output":   output,
				"exitCode": -1,
				"timedOut": true,
			})
			return
		}
		failErr(waitErr)
	}

	writeJSON(map[string]any{
		"output":   output,
		"exitCode": exitCode,
		"timedOut": exitCode == 124,
	})
}

func cmdRead(args []string) {
	fs := flag.NewFlagSet("read", flag.ExitOnError)
	sandboxID := fs.String("sandbox-id", "", "Sandbox ID")
	remotePath := fs.String("remote", "", "Remote file path")
	localPath := fs.String("local", "", "Local output file path")
	_ = fs.Parse(args)

	if *sandboxID == "" || *remotePath == "" || *localPath == "" {
		fail("bad_input", "read requires --sandbox-id, --remote, and --local", false, false)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	mc, err := newClient()
	if err != nil {
		failErr(err)
	}
	defer mc.Close()

	sb, err := mc.Sandboxes.FromID(ctx, *sandboxID, nil)
	if err != nil {
		failErr(err)
	}

	if err := sb.Filesystem.CopyToLocal(ctx, *remotePath, *localPath, nil); err != nil {
		failErr(err)
	}

	writeJSON(map[string]any{"ok": true})
}

func cmdWrite(args []string) {
	fs := flag.NewFlagSet("write", flag.ExitOnError)
	sandboxID := fs.String("sandbox-id", "", "Sandbox ID")
	remotePath := fs.String("remote", "", "Remote file path")
	localPath := fs.String("local", "", "Local input file path")
	_ = fs.Parse(args)

	if *sandboxID == "" || *remotePath == "" || *localPath == "" {
		fail("bad_input", "write requires --sandbox-id, --remote, and --local", false, false)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	mc, err := newClient()
	if err != nil {
		failErr(err)
	}
	defer mc.Close()

	sb, err := mc.Sandboxes.FromID(ctx, *sandboxID, nil)
	if err != nil {
		failErr(err)
	}

	parent := path.Dir(*remotePath)
	if parent != "" && parent != "." && parent != "/" {
		_ = sb.Filesystem.MakeDirectory(ctx, parent, nil)
	}

	if err := sb.Filesystem.CopyFromLocal(ctx, *localPath, *remotePath, nil); err != nil {
		failErr(err)
	}

	writeJSON(map[string]any{"ok": true})
}

func cmdPublish(args []string) {
	fs := flag.NewFlagSet("publish", flag.ExitOnError)
	sandboxID := fs.String("sandbox-id", "", "Sandbox ID")
	port := fs.Int("port", 0, "Container port to publish")
	_ = fs.Parse(args)

	if *sandboxID == "" || *port <= 0 || *port > 65535 {
		fail("bad_input", "publish requires --sandbox-id and a valid --port", false, false)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	mc, err := newClient()
	if err != nil {
		failErr(err)
	}
	defer mc.Close()

	sb, err := mc.Sandboxes.FromID(ctx, *sandboxID, nil)
	if err != nil {
		failErr(err)
	}

	tunnels, err := sb.Tunnels(ctx, 15*time.Second, nil)
	if err != nil {
		failErr(err)
	}

	if t, ok := tunnels[*port]; ok && t != nil && t.URL() != "" {
		writeJSON(map[string]any{"url": t.URL()})
		return
	}

	// Dynamic port fallback: forward the pre-declared proxyPort -> 127.0.0.1:<port> inside the sandbox.
	t, ok := tunnels[proxyPort]
	if !ok || t == nil || t.URL() == "" {
		fail("port_unavailable", fmt.Sprintf("Port %d is not exposed by this Modal sandbox. Pre-exposed ports: 3000, 5173, 6080, 8000, 8080, 8888, 9222.", *port), false, false)
	}

	pyProxy := fmt.Sprintf(`python3 -c '
import asyncio, os, signal, sys
pidfile = "/tmp/notchi_port_proxy.pid"
try:
    old = int(open(pidfile).read().strip())
    os.kill(old, signal.SIGTERM)
except Exception:
    pass
if os.fork() > 0:
    sys.exit(0)
os.setsid()
open(pidfile, "w").write(str(os.getpid()))
async def pipe(r, w):
    try:
        while True:
            d = await r.read(65536)
            if not d: break
            w.write(d)
            await w.drain()
    except Exception:
        pass
    finally:
        try: w.close()
        except Exception: pass
async def handle(cr, cw):
    try:
        ur, uw = await asyncio.open_connection("127.0.0.1", %d)
    except Exception:
        cw.close()
        return
    await asyncio.gather(pipe(cr, uw), pipe(ur, cw))
async def main():
    srv = await asyncio.start_server(handle, "0.0.0.0", %d)
    async with srv:
        await srv.serve_forever()
asyncio.run(main())
' >/dev/null 2>&1`, *port, proxyPort)

	p, err := sb.Exec(ctx, []string{"bash", "-lc", pyProxy}, &modal.SandboxExecParams{
		Timeout: 10 * time.Second,
	})
	if err != nil {
		failErr(err)
	}
	_, _ = p.Wait(ctx, nil)

	writeJSON(map[string]any{"url": t.URL()})
}

func main() {
	if len(os.Args) < 2 {
		fail("bad_usage", "usage: notchi-modal-helper <verify|ensure|exec|read|write|publish>", false, false)
	}
	sub := os.Args[1]
	rest := os.Args[2:]

	switch sub {
	case "verify":
		cmdVerify()
	case "ensure":
		cmdEnsure(rest)
	case "exec":
		cmdExec()
	case "read":
		cmdRead(rest)
	case "write":
		cmdWrite(rest)
	case "publish":
		cmdPublish(rest)
	default:
		fail("bad_usage", "unknown subcommand: "+sub, false, false)
	}
}
