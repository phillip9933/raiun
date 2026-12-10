# Source only from the isolated Simulator workflow after it creates and boots a new device.
held_tls_start() {
  local tls_evidence_prefix="${1:-held}"
  case "$tls_evidence_prefix" in held|local-tls) ;; *) return 1 ;; esac
  [[ "$simulator" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]
  if lsof -nP -iTCP:18765 -sTCP:LISTEN -t | grep -q .; then
    echo 'The fixed synthetic TLS port is already in use.' >&2
    return 1
  fi
  tls_dir=$(mktemp -d "$RUNNER_TEMP/RaiunHeldTLS.XXXXXX")
  (
    umask 077
    cd "$tls_dir"
    cat > root.cnf <<'CONFIG'
[req]
distinguished_name = dn
prompt = no
x509_extensions = extensions
[dn]
CN = Disposable Raiun Simulator Fixture Root
[extensions]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
CONFIG
    cat > leaf.ext <<'CONFIG'
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
CONFIG
    openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
      -config root.cnf -keyout root.key -out root.pem > /dev/null 2>&1
    openssl req -new -newkey rsa:2048 -nodes -sha256 -subj /CN=127.0.0.1 \
      -keyout leaf.key -out leaf.csr > /dev/null 2>&1
    openssl x509 -req -in leaf.csr -CA root.pem -CAkey root.key -set_serial 2 \
      -extfile leaf.ext -sha256 -days 1 -out leaf.pem > /dev/null 2>&1
    openssl verify -purpose sslserver -CAfile root.pem leaf.pem
    openssl x509 -in root.pem -outform DER -out root.cer
  ) > "$EVIDENCE/$tls_evidence_prefix-certificate-check.txt"
  xcrun simctl keychain "$simulator" add-root-cert "$tls_dir/root.cer" \
    > "$EVIDENCE/$tls_evidence_prefix-simulator-trust.log" 2>&1
  python3 -u loopback.py --tls "$tls_dir/leaf.pem" "$tls_dir/leaf.key" \
    > "$EVIDENCE/$tls_evidence_prefix-server.log" 2>&1 &
  fixture_pid=$!
  for attempt in {1..24}; do
    kill -0 "$fixture_pid"
    if grep -Fxq 'Synthetic iOS fixture on 127.0.0.1:18765' "$EVIDENCE/$tls_evidence_prefix-server.log"; then
      break
    fi
    sleep 0.25
  done
  lsof -nP -a -p "$fixture_pid" -iTCP:18765 -sTCP:LISTEN \
    | tee "$EVIDENCE/$tls_evidence_prefix-listener.txt"
  grep -Fq '127.0.0.1:18765 (LISTEN)' "$EVIDENCE/$tls_evidence_prefix-listener.txt"
  if grep -Fq '*:18765' "$EVIDENCE/$tls_evidence_prefix-listener.txt"; then return 1; fi
  ready_status=$(curl --noproxy '*' --cacert "$tls_dir/root.pem" --max-time 5 \
    -sS -o /dev/null -w '%{http_code}' https://127.0.0.1:18765/held-ready)
  [[ "$ready_status" == 409 ]]
  printf '%s\n' '{"simulator_root_install":"command-passed","host_explicit_ca_probe":409,"simulator_daemon_trust":"requires-native-result"}' \
    > "$EVIDENCE/$tls_evidence_prefix-tls-preflight.json"
}

held_tls_cleanup() {
  if [[ -n "$tls_dir" ]]; then
    rm -f -- "$tls_dir"/{root.cnf,leaf.ext,root.key,root.pem,root.cer,leaf.key,leaf.csr,leaf.pem}
    rmdir -- "$tls_dir"
  fi
}
