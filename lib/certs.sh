#!/usr/bin/env bash
# Certificates (Appendix B of the guide) and CoreConfig TLS settings.

configure_cert_metadata() {
  local f=$TAK_DIR/certs/cert-metadata.sh
  [[ -f $f ]] || die "Missing $f"
  task "Writing certificate settings"
  set_shell_var "$f" COUNTRY             "$CERT_COUNTRY"
  set_shell_var "$f" STATE               "$CERT_STATE"
  set_shell_var "$f" CITY                "$CERT_CITY"
  set_shell_var "$f" ORGANIZATION        "$CERT_ORG"
  set_shell_var "$f" ORGANIZATIONAL_UNIT "$CERT_OU"
  set_shell_var "$f" CAPASS              "$CERT_PASS"
  ok "Wrote certificate settings to cert-metadata.sh"
}

generate_certs() {
  local files=$TAK_DIR/certs/files u

  if [[ $FORCE_CERTS == 1 && -d $files ]]; then
    local backup
    backup="$files.bak-$(date +%Y%m%d-%H%M%S)"
    mv "$files" "$backup"
    warn "Moved existing certificates to $backup"
  fi

  if [[ -f $files/ca.pem ]]; then
    ok "Root CA already exists — keeping it"
  else
    task "Creating root CA '$CA_NAME'"
    tak_exec "cd /opt/tak/certs && ./makeRootCa.sh --ca-name '$CA_NAME'"
    ok "Created root CA '$CA_NAME'"
  fi

  if [[ -f $files/$SERVER_CERT_NAME.jks ]]; then
    ok "Server certificate already exists"
  else
    task "Creating server certificate"
    tak_exec "cd /opt/tak/certs && ./makeCert.sh server '$SERVER_CERT_NAME'"
    ok "Created server certificate '$SERVER_CERT_NAME'"
  fi

  select_client_signing_ca

  for u in admin $USERS; do
    if [[ -f $files/$u.p12 ]]; then
      ok "Client certificate for $u already exists"
    else
      task "Creating client certificate for $u"
      tak_exec "cd /opt/tak/certs && ./makeCert.sh client '$u'"
      ok "Created client certificate for $u"
    fi
  done
}

# makeCert.sh signs with whatever CA is in ca.pem / ca-do-not-share.key. The server cert is
# always signed by the root; this picks the CA for the client certs made after it:
# the intermediate if INTERMEDIATE_CA_NAME is set, otherwise the root (makeRootCa.sh keeps
# root-ca.* copies, so the root can be put back if the setting is cleared later).
select_client_signing_ca() {
  local files=$TAK_DIR/certs/files src key

  if [[ -z $INTERMEDIATE_CA_NAME ]]; then
    src=root-ca key=root-ca-do-not-share.key
  else
    src=$INTERMEDIATE_CA_NAME key=$INTERMEDIATE_CA_NAME.key
    if [[ -f $files/$src.pem ]]; then
      ok "Intermediate CA '$src' already exists — keeping it"
    else
      task "Creating intermediate CA '$src'"
      # makeCert.sh asks whether to make the new CA the signing CA; answer yes.
      tak_exec "cd /opt/tak/certs && echo y | ./makeCert.sh ca '$src'"
      [[ -f $files/$src.pem ]] || die "makeCert.sh did not create $files/$src.pem"
      ok "Created intermediate CA '$src', signed by '$CA_NAME'"
      local u old=''
      for u in admin $USERS; do
        if [[ -f $files/$u.p12 ]]; then old+=" $u"; fi
      done
      if [[ -n $old ]]; then
        warn "Existing client certs are still signed by the root CA:$old. Re-run with --force-certs to reissue everything from a new CA."
      fi
    fi
  fi

  [[ -f $files/$src.pem ]] || { log "No $src.pem — leaving ca.pem as is"; return 0; }
  if [[ "$(cat "$files/$src.pem")" != "$(cat "$files/ca.pem")" ]]; then
    log "Switching the signing CA (ca.pem) to $src"
    tak_exec "cd /opt/tak/certs/files && cp '$src.pem' ca.pem && cp '$key' ca-do-not-share.key && cp '$src-trusted.pem' ca-trusted.pem"
  fi
  ok "Client certificates are signed by '${INTERMEDIATE_CA_NAME:-$CA_NAME}'"
}

# Point CoreConfig at the right keystore and passwords. Edits both CoreConfig.xml and the
# example it's generated from, whichever exist, so first start picks the settings up too.
configure_coreconfig() {
  local cc pass_esc trust=truststore-root
  pass_esc=$(printf '%s' "$CERT_PASS" | sed -e 's/[#&]/\\&/g')
  # Client connections (8089, 8443) must trust the CA that signs client certs. WinTAK sends only
  # its own cert, not the chain, so with the root alone it fails "peer not verified" every 15 s.
  # truststore-<intermediate>.jks holds the intermediate and the root, so root-signed certs still work.
  if [[ -n $INTERMEDIATE_CA_NAME && -f $TAK_DIR/certs/files/truststore-$INTERMEDIATE_CA_NAME.jks ]]; then
    trust=truststore-$INTERMEDIATE_CA_NAME
  fi
  for cc in "$TAK_DIR/CoreConfig.xml" "$TAK_DIR/CoreConfig.example.xml"; do
    [[ -f $cc ]] || continue
    sed -i -E \
      -e "s#keystorePass=\"[^\"]*\"#keystorePass=\"${pass_esc}\"#g" \
      -e "s#truststorePass=\"[^\"]*\"#truststorePass=\"${pass_esc}\"#g" \
      -e "s#keystoreFile=\"certs/files/takserver\.jks\"#keystoreFile=\"certs/files/${SERVER_CERT_NAME}.jks\"#g" \
      -e "s#truststoreFile=\"certs/files/truststore-[^\"]*\.jks\"#truststoreFile=\"certs/files/${trust}.jks\"#g" \
      "$cc"
  done
  ok "CoreConfig TLS settings updated (client truststore: $trust.jks)"
}

wait_for_tak() {
  local deadline=$((SECONDS + START_TIMEOUT))
  task "Waiting for TAK Server to come up (first start is slow)"
  log "Waiting up to ${START_TIMEOUT}s for port 8443"
  until (exec 3<>/dev/tcp/127.0.0.1/8443) 2>/dev/null; do
    if (( SECONDS > deadline )); then
      die "TAK Server did not come up within ${START_TIMEOUT}s. Check logs in $TAK_DIR/logs/ (takserver-messaging.log, takserver-api.log)."
    fi
    sleep 5
  done
  ok "TAK Server is listening"
}

# UserManager talks to the running server, which can lag behind the port opening.
user_manager() {
  local attempt
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if tak_exec_root "cd /opt/tak && java -jar utils/UserManager.jar $1"; then return 0; fi
    log "UserManager not ready yet (attempt $attempt) — retrying in 10s"
    sleep 10
  done
  return 1
}

register_users() {
  task "Giving the admin certificate admin rights"
  user_manager "certmod -A certs/files/admin.pem" || die "Could not register admin certificate"
  ok "admin certificate has admin rights"

  if [[ -z $USER_GROUPS ]]; then return 0; fi
  local u g group_args=''
  for g in $USER_GROUPS; do group_args+=" -g '$g'"; done
  for u in $USERS; do
    task "Adding $u to groups"
    user_manager "certmod$group_args certs/files/$u.pem" || die "Could not add $u to groups"
    ok "$u added to groups: $USER_GROUPS"
  done
}
