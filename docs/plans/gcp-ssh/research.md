# dilu-gcp-ssh: research (2026-12-26)

Revision 2 (2026-12-26): the plan overrides this file where they differ. Host keys: ed25519 only. The relay dial always sends `newWebsocket=True` (no fallback). OS Login user is the service account email only (no `client_id` form). Server DATA is accepted up to 64 KiB and server ACKs are ignored. Key expiry is 5 minutes.

Source strength: A = Google docs or Google SDK source (read via mirrors: iith old copy, twistedpair/google-cloud-sdk newer copy); B = third-party Go code or write-up; C = forum or issue. Nothing was built or run.

## 0. Environment

- infra `scripts/gcp/bootstrap.sh` grants ci-deploy:
  - `roles/iap.tunnelResourceAccessor` on the project, condition `destination.port == 22`.
  - `roles/compute.viewer` and `roles/compute.osAdminLogin` on the VM.
  - A custom role with `compute.projects.get`.
  - `roles/iam.serviceAccountUser` on the VM's attached SA, if any.
- The VM has metadata `enable-oslogin=TRUE` and `enable-guest-attributes=TRUE`, both enabled after VM creation.
- The firewall allows 35.235.240.0/20 to tcp:22, tag `iap-ssh`.
- The dilu final stage is `gcr.io/distroless/cc-debian13:nonroot`. A static binary runs there. CA certificates are believed present, unverified.
- Current module versions (A, proxy.golang.org):
  - golang.org/x/oauth2 v0.38.0 (2026-11-06).
  - golang.org/x/crypto v0.62.0 (2026-12-15).
  - github.com/coder/websocket v1.8.17 (2026-12-18), zero dependencies.
  - gorilla/websocket v1.5.3 (2024-06-14).
- oauth2 and crypto declare `go 1.26.0`, so a Go 1.26+ toolchain is needed.

## 1. Access token from the JSON key (confidence high)

```go
creds, err := google.CredentialsFromJSON(ctx, keyJSON, "https://www.googleapis.com/auth/cloud-platform")
ts := creds.TokenSource // refreshes; tokens last about 1 h
```

- `JWTConfigFromJSON` also works and accepts SA keys only.
- Scope: use `cloud-platform` for all three services. The IAP scope is undocumented and gcloud sends cloud-platform. IAM limits ci-deploy, not the scope.
- Call `ts.Token()` on every websocket dial.
- Dependencies: oauth2 brings `cloud.google.com/go/compute/metadata`. crypto/ssh links mainly x/sys.

## 2. OS Login (REST high, permissions medium)

- **Import:** `POST https://oslogin.googleapis.com/v1/users/{user}:importSshPublicKey?projectId=P`.
  - `{user}` is the SA email or uniqueId. That the email form works is unverified: docs say "unique ID" in places.
  - Body: `{"key":"ssh-ed25519 AAAA...","expirationTimeUsec":"<string, µs since epoch>"}`.
  - Response:
    ```
    {"loginProfile":{"name":..., "posixAccounts":[{"username","uid","gid","homeDirectory","primary",...}], "sshPublicKeys":{"<fingerprint>":{"key","expirationTimeUsec","fingerprint","name"}}}}
    ```
  - Take `username` from the `primary: true` entry. Never construct it (it looks like `sa_<uniqueId>`, B only).
  - gcloud always sends `projectId`. Send it.
- **Expiry:** now + 10 to 15 min. OS Login removes the key at expiry.
- **Delete:** `DELETE https://oslogin.googleapis.com/v1/users/{user}/sshPublicKeys/{fingerprint}`, using the fingerprint string exactly as the import response gives it. Best effort, in a defer with its own short context.
- **Permission:** whether osAdminLogin plus self-identity suffices to import its own key is probably yes but unverified. Google's image test does exactly this. The first live run settles it.

## 3. IAP TCP relay (layouts high, close codes medium)

- **URL:** `wss://tunnel.cloudproxy.app/v4/connect?project=P&port=22&zone=Z&instance=VM&interface=nic0`.
  - Newer gcloud adds `&newWebsocket=True`; cedws omits it. Omit first, add it if handshakes fail.
- **Headers:** `Authorization: Bearer <token>`, `Origin: bot:iap-tunneler`.
- **Subprotocol:** `relay.tunnel.cloudproxy.app`.
- **Compression:** none.
- **Frames:** binary websocket messages, big-endian, `tag` uint16:

  | tag | name | dir | layout |
  |---|---|---|---|
  | 0x0001 | CONNECT_SUCCESS_SID | s→c | tag(2) len(4) sid(len) |
  | 0x0002 | RECONNECT_SUCCESS_ACK | s→c | tag(2) ack(8) |
  | 0x0004 | DATA | both | tag(2) len(4) payload(len ≤ 16384) |
  | 0x0007 | ACK | both | tag(2) ack(8) |

  - The first server message must be CONNECT_SUCCESS_SID, otherwise it is a protocol error.
  - The SID is opaque bytes. Do not parse it as a number.
  - Discard unknown tags.
- **Ack:**
  - `ack` is the cumulative count of DATA payload bytes received.
  - The client sends an ACK once unacked bytes exceed 32768, and gcloud also after 2 s idle.
  - Server ACKs: error if one arrives before connect, decreases, or exceeds bytes sent.
- **Writes:** split into chunks of at most 16384 bytes. Treat a received frame over 16384 as a protocol error.
- **Reconnect:**
  - Endpoint: `wss://tunnel.cloudproxy.app/v4/reconnect?sid=..&ack=..&zone=Z`.
  - gcloud retries for up to 15 min; v1 skips reconnect, so a dropped relay fails the run.
  - cedws has no reconnect, and davidspek's reconnect is doubtful.
- **Close codes:**

  | code | meaning | source |
  |---|---|---|
  | 4003 | cannot reach port (VM not ready or firewall) | A hint |
  | 4004 | re-auth needed: refresh token, redial once | A |
  | 4033 | not authorised | B/C |
  | 4047 | instance, zone or project not found | B/C |
  | 4077 | reconnect takeover failed | C |
  | HTTP 40x on handshake | missing permission | A |

- **Dial:** wait for the SID frame before returning the conn, so auth errors surface at dial time.
- **Libraries:**
  - cedws/iapc: MIT or GPL-3, uses coder/websocket, no reconnect.
  - davidspek/go-iap-tunnel: Apache-2.0, 1 star, parses the SID as uint64 (wrong).
  - Recommendation: reimplement about 200 lines, using gcloud `iap_tunnel_websocket_utils.py` as the spec and cedws as a cross-check. If code is copied, keep the MIT notice.
- **Limits:** IAP drops sessions idle for 1 h. It is not for bulk transfer.

## 4. Host key verification (call high, format medium, permission low)

- **Call:** `GET https://compute.googleapis.com/compute/v1/projects/{p}/zones/{z}/instances/{vm}/getGuestAttributes?queryPath=hostkeys/`.
- **Response:** `{"queryValue":{"items":[{"namespace":"hostkeys","key":"ssh-ed25519","value":"AAAAC3..."}]}}`. `key` is the type and `value` is the base64 blob (gcloud uses `value.split()[0]`). gcloud accepts ssh-rsa, ssh-ed25519 and ecdsa-sha2-nistp256.
- **Parsing:** `ssh.ParseAuthorizedKey([]byte(key+" "+value))`.
- **Permission:** needs `compute.instances.getGuestAttributes`. That compute.viewer holds it is B only. Verify live.
- **gcloud's use:** it sets StrictHostKeyChecking=yes when the keys came from guest attributes.
- **Plan:**
  - Pin the keys and compare marshalled bytes.
  - Fail if no keys are found (no trust on first use).
  - Restrict HostKeyAlgorithms to the pinned types. RSA keys sign as rsa-sha2-256/512.
- **Risk:** the agent reportedly publishes keys at boot, so a VM with guest attributes enabled after creation may need a reboot before keys appear (C, unverified).
- **Trust caveat:** anything on the VM that reaches the metadata server can write guest attributes. Pinning proves the key came via Google, not that the VM is clean.

## 5. Go SSH client (high)

```go
sc, chans, reqs, err := ssh.NewClientConn(tunnelConn, addr, cfg) // cfg.User = posix username, Auth = PublicKeys(signer)
client := ssh.NewClient(sc, chans, reqs)
s, _ := client.NewSession() // no PTY, so stdout and stderr stay separate
s.Stdin, s.Stdout, s.Stderr = script, os.Stdout, os.Stderr
err = s.Run("sudo bash -s")
```

- **Exit status:**
  - `Run` returns nil for status 0.
  - `*ssh.ExitError` carries `ExitStatus()`: pass it through.
  - `*ssh.ExitMissingError` means no status was sent: a distinct failure.
  - Any other error is a transport error with unknown remote state.
- **Stdin:** `Wait` waits for the stdin copy, so stdin must reach EOF.
- **Timeouts:** `ClientConfig.Timeout` does nothing on a pre-made conn. Wrap the handshake in your own deadline.
- **Keepalive:** `keepalive@openssh.com` every 30 s, and tear down on error or a 15 s timeout.
- **Key:** a fresh ed25519 key per run, in memory only.

## 6. Websocket library and size

- Use coder/websocket.
  - ISC licence, zero dependencies, context-aware.
  - `DialOptions{HTTPHeader, Subprotocols}`, and `CloseStatus(err)` returns the 4xxx code.
  - Set the read limit explicitly (default 32768).
  - Use message Read/Write. Do not use `websocket.NetConn`: the relay needs message framing.
- Estimated binary size (not built): 6 to 8 MB with `CGO_ENABLED=0 -trimpath -ldflags "-s -w"`.

## 7. Retries

- gcloud does not retry the connect (one 60 s open), and reconnects mid-stream on failure.
- gcloud ssh retries exit 255 for 60 s, sleeping 5 s between tries.
- Recommended v1 policy:
  - Retry the whole attempt (token, tunnel, SSH handshake and auth) for up to about 60 s with 5 s sleeps, only before the remote command starts. Never retry after `session.Start`.
  - Transient: network errors, close 1006, 4003, 4077, handshake 5xx or 429, and SSH auth failure right after import (key propagation).
  - Permanent: handshake 401/403/404, 4033, 4047, and a missing or mismatched host key.
  - 4004: refresh the token and redial once.

## Open risks

1. `projectId` necessity, and whether osAdminLogin allows importing its own key.
2. compute.viewer and getGuestAttributes.
3. Guest attributes may be empty until a reboot.
4. Whether `newWebsocket=True` is needed, and the IAP scope.
5. 4033 and 4047 come from non-Google sources.
6. With no reconnect, a mid-run drop fails the job with unknown remote state.
7. The 1 h idle drop, and whether keepalive prevents it.
8. Go 1.26 toolchain, distroless CA certificates and binary size are unchecked.
9. The SDK source was read via mirrors only.
