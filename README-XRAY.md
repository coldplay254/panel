# Phase 2 — Xray integration preview

Existing SSH installer preserved. New Xray screen uses a restricted local 3x-ui API adapter behind existing panel authentication and CSRF checks. Advanced JSON editing is provided, not a polished protocol-specific form.

## Test deployment (fresh disposable Ubuntu/Debian VPS)
1. Run `bash ws-install.sh` as root as before.
2. Optionally install upstream 3x-ui v2.9.3. Download and review https://raw.githubusercontent.com/mhsanaei/3x-ui/v2.9.3/install.sh before running `bash install.sh v2.9.3`. Choose an unused admin port; do not let its certificate setup disrupt existing SSH TLS services. Upstream installer is interactive and not bundled or automatically executed.
3. For a dedicated new 3x-ui installation, run `bash configure-xray.sh` as root. This changes its administrative credentials and binds its panel to loopback. The adapter requires local HTTP (no panel TLS or 2FA); do not disable protections on an existing public panel. Confirm `ss -lntp` shows the administrative listener on 127.0.0.1 only. If upstream configured TLS, configure local HTTP via upstream settings before connecting the adapter. Do not expose the admin port in the firewall.
4. Open VPN Manager > Xray Manager. Refresh, check server status, create an inbound on an unused port, add a client using protocol-appropriate JSON, then test with the Android client. Open only the required public inbound ports manually.

The adapter stores its generated credentials in /etc/sshws/xray-api.json (root-only). Do not share this file. Existing SSH backups do not include Xray; use upstream backup separately. TCP port checks on new inbounds are advisory, not exhaustive (UDP, edits and race conditions are not covered).

Implemented: list/add/edit/delete inbounds and clients, JSON settings copy, inbound traffic totals, server status and restart. Not implemented: protocol-specific forms, URI/QR export, unified quotas/backup, automatic upstream installation, live integration tests. No claim of production readiness. 3x-ui is a separate upstream GPLv3 project: https://github.com/MHSanaei/3x-ui/tree/v2.9.3 .
