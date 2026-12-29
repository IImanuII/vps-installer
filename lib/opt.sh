# shellcheck shell=bash
# /opt/vps: script, librerie e template dell'installer.

# Cartella dei link ai comandi da lanciare con sudo: /opt/vps/bin non è nel
# secure_path di sudo su Debian, /usr/local/sbin sì.
: "${VPS_SBIN:=/usr/local/sbin}"
: "${SUDOERS_D:=/etc/sudoers.d}"
: "${CRON_D:=/etc/cron.d}"
: "${SYSTEMD_DIR:=/etc/systemd/system}"

opt_install_files() {
  local t
  install -d -m 755 "$VPS_OPT" "$VPS_OPT/bin" "$VPS_OPT/lib" "$VPS_OPT/templates"
  install -d -m 700 "$VPS_OPT/secrets"
  install -m 644 "$VPS_ROOT"/lib/*.sh "$VPS_OPT/lib/"
  install -m 644 "$VPS_ROOT"/templates/* "$VPS_OPT/templates/"
  install -m 755 "$VPS_ROOT"/tools/vps-* "$VPS_OPT/bin/"
  install -d -m 755 "$VPS_SBIN"
  for t in vps-panel-install vps-panel-update; do
    ln -sfn "$VPS_OPT/bin/$t" "$VPS_SBIN/$t"
  done
}

# opt_tools_only — aggiorna gli script su una VPS già installata, senza procedura guidata.
opt_tools_only() {
  [[ -f "$(manifest_path)" ]] || die "Manifest assente: macchina mai installata con questo installer. Lancia install.sh senza --tools-only."
  opt_install_files
  opt_system_files
  manifest_set '.installer_version = $v' --arg v "$VPS_INSTALLER_VERSION"
  log "Script di /opt/vps aggiornati alla versione $VPS_INSTALLER_VERSION."
}

# opt_panel_pool — sulle installazioni fatte prima della 1.5.2 il pool del
# pannello non ha /opt/vps/bin in open_basedir: la dashboard non legge l'elenco
# degli script. Si aggiunge solo quel percorso (cartella di root, script di
# sola lettura), si verifica con php-fpm -t e si ricarica; se qualcosa non va
# torna il file di prima.
opt_panel_pool() {
  local m ver f bak
  m="$(manifest_path)"
  ver="$(jq -r '.components.php // empty' "$m")"
  [[ -n "$ver" && "$(jq -r '.panel != null' "$m")" == true ]] || return 0
  f="${PANEL_POOL_FILE:-/etc/php/$ver/fpm/pool.d/panel.conf}"
  [[ -f "$f" ]] || return 0
  grep -q '^php_admin_value\[open_basedir\]' "$f" || return 0
  if grep '^php_admin_value\[open_basedir\]' "$f" | grep -qF "$VPS_OPT/bin/"; then
    return 0
  fi
  bak="$(mktemp)"
  cp -p "$f" "$bak"
  sed -i "/^php_admin_value\[open_basedir\]/ s#\$#:$VPS_OPT/bin/#" "$f"
  if "php-fpm$ver" -t >>"$VPS_LOG" 2>&1 && systemctl reload "php$ver-fpm" >>"$VPS_LOG" 2>&1; then
    rm -f "$bak"
    log "Pool del pannello: $VPS_OPT/bin/ aggiunto a open_basedir"
  else
    mv -f "$bak" "$f"
    log "ATTENZIONE: pool del pannello non aggiornato (php-fpm -t o reload falliti), lasciato com'era"
  fi
}

# opt_site_pools — Debian spegne la pulizia delle sessioni di PHP (gc_probability 0) e la
# sostituisce con un cron che guarda solo la cartella predefinita: le sessioni dei siti,
# in <radice>/tmp, restavano per sempre. Fino alla 1.12.0 i pool non avevano queste righe:
# si aggiungono senza riscrivere il file, che può avere valori cambiati a mano. Con
# php-fpm -t o reload falliti tornano i file di prima e --tools-only prosegue.
opt_site_pools() {
  local ver dir f bak
  local todo=()
  ver="$(jq -r '.components.php // empty' "$(manifest_path)")"
  [[ -n "$ver" ]] || return 0
  dir="${PHP_POOL_D:-/etc/php/$ver/fpm/pool.d}"
  for f in "$dir"/site_*.conf; do
    [[ -f "$f" ]] || continue
    grep -q 'session\.gc_probability' "$f" && continue
    grep -q '^php_admin_value\[session\.save_path\]' "$f" || continue
    todo+=("$f")
  done
  ((${#todo[@]})) || return 0
  bak="$(mktemp -d)"
  cp -p "${todo[@]}" "$bak/"
  for f in "${todo[@]}"; do
    sed -i '/^php_admin_value\[session\.save_path\]/a php_value[session.gc_probability] = 1\nphp_value[session.gc_divisor] = 1000' "$f"
  done
  if "php-fpm$ver" -t >>"$VPS_LOG" 2>&1 && systemctl reload "php$ver-fpm" >>"$VPS_LOG" 2>&1; then
    log "Pool dei siti: pulizia delle sessioni attivata (${#todo[@]})"
  else
    cp -p "$bak"/* "$dir/"
    log "ATTENZIONE: pool dei siti non aggiornati (php-fpm -t o reload falliti), lasciati com'erano"
  fi
  rm -rf "$bak"
}

# php_tz_write VER TZ — scrive date.timezone = TZ in 91-vps-timezone.ini, per fpm e per
# cli. Un file già uguale non si tocca; PHP_TZ_CHANGED=1 se almeno uno è cambiato.
# Senza date.timezone PHP 8.2-8.4.29-1 usava UTC, dalla 8.4.29-2 di Sury il fuso del
# sistema: scritto qui non dipende più dai pacchetti.
php_tz_write() {
  local ver="$1" tz="$2" sapi d want
  PHP_TZ_CHANGED=0
  want="$(printf '; vps-installer: fuso orario di PHP, uguale a quello del sistema\ndate.timezone = %s' "$tz")"
  for sapi in fpm cli; do
    d="${PHP_ETC:-/etc/php}/$ver/$sapi/conf.d"
    [[ -d "$d" ]] || continue
    [[ -f "$d/91-vps-timezone.ini" && "$(cat "$d/91-vps-timezone.ini")" == "$want" ]] && continue
    printf '%s\n' "$want" >"$d/91-vps-timezone.ini"
    chmod 644 "$d/91-vps-timezone.ini"
    PHP_TZ_CHANGED=1
  done
}

# system_timezone — il fuso del sistema (es. Europe/Rome).
system_timezone() {
  local tz
  tz="$(timedatectl show -p Timezone --value 2>/dev/null)"
  if [[ -z "$tz" ]]; then
    tz="$(readlink -f /etc/localtime 2>/dev/null)"
    tz="${tz#*/zoneinfo/}"
  fi
  printf '%s' "$tz"
}

# opt_php_timezone — sulle VPS già installate (fino alla 1.13.2) PHP non ha date.timezone:
# lo si scrive uguale al fuso del sistema, si verifica con php-fpm -t e si ricarica. Se
# qualcosa non va tornano i file di prima e --tools-only prosegue.
opt_php_timezone() {
  local ver tz sapi d bak
  ver="$(jq -r '.components.php // empty' "$(manifest_path)")"
  [[ -n "$ver" ]] || return 0
  tz="$(system_timezone)"
  if ! valid_timezone "$tz"; then
    log "ATTENZIONE: fuso orario del sistema non riconosciuto ($tz): date.timezone di PHP non impostato"
    return 0
  fi
  bak="$(mktemp -d)"
  for sapi in fpm cli; do
    d="${PHP_ETC:-/etc/php}/$ver/$sapi/conf.d"
    [[ -f "$d/91-vps-timezone.ini" ]] && cp -p "$d/91-vps-timezone.ini" "$bak/$sapi"
  done
  php_tz_write "$ver" "$tz"
  if ((PHP_TZ_CHANGED)); then
    if "php-fpm$ver" -t >>"$VPS_LOG" 2>&1 && systemctl reload "php$ver-fpm" >>"$VPS_LOG" 2>&1; then
      log "PHP: date.timezone = $tz"
    else
      for sapi in fpm cli; do
        d="${PHP_ETC:-/etc/php}/$ver/$sapi/conf.d"
        if [[ -f "$bak/$sapi" ]]; then
          cp -p "$bak/$sapi" "$d/91-vps-timezone.ini"
        else
          rm -f "$d/91-vps-timezone.ini"
        fi
      done
      log "ATTENZIONE: date.timezone di PHP non impostato (php-fpm -t o reload falliti), lasciato com'era"
    fi
  fi
  rm -rf "$bak"
}

# opt_panel_vhost — le installazioni precedenti alla 1.6.0 hanno il vhost del
# pannello senza fastcgi_read_timeout: le operazioni sui file (fino a 120 s)
# verrebbero tagliate dal default di nginx (60 s). Si aggiunge la riga
# `fastcgi_read_timeout 150s;` subito dopo il fastcgi_pass del pool del pannello,
# si verifica con nginx -t e si ricarica; se qualcosa non va torna il file di
# prima e --tools-only prosegue.
opt_panel_vhost() {
  local m dom f bak err
  m="$(manifest_path)"
  dom="$(jq -r '.panel.domain // empty' "$m")"
  [[ -n "$dom" ]] || return 0
  f="${PANEL_VHOST_FILE:-${NGINX_CONF_D:-/etc/nginx/conf.d}/$dom.conf}"
  [[ -f "$f" ]] || return 0
  grep -q 'fastcgi_read_timeout' "$f" && return 0
  grep -q '^[[:space:]]*fastcgi_pass .*-fpm-panel\.sock;' "$f" || return 0
  bak="$(mktemp)"
  cp -p "$f" "$bak"
  sed -i 's/^\([[:space:]]*\)\(fastcgi_pass .*-fpm-panel\.sock;\)/&\n\1fastcgi_read_timeout 150s;/' "$f"
  if err="$(nginx_check)" && systemctl reload nginx >>"$VPS_LOG" 2>&1; then
    rm -f "$bak"
    log "Vhost del pannello: aggiunto fastcgi_read_timeout 150s"
  else
    mv -f "$bak" "$f"
    log "ATTENZIONE: vhost del pannello non aggiornato (nginx -t o reload falliti${err:+: $err}), lasciato com'era"
  fi
}

# opt_pma_snippet — il blocco /pma/ del vhost del pannello segue il modello: dalla 1.7.7 ha un
# burst suo (al primo accesso phpMyAdmin chiede decine di file e il burst=20 del pannello ne
# respingeva con 429: pagina bianca). Si riscrive solo se diverso, nginx -t prima del reload,
# altrimenti torna il file di prima. Senza phpMyAdmin installato non si crea niente.
opt_pma_snippet() {
  local f="$NGINX_SNIPPETS/panel.d/pma.conf" new bak err
  [[ -f "$f" ]] || return 0
  new="$(mktemp)"
  render_template "$VPS_TEMPLATES/nginx-pma.conf.tmpl" "$new" 644 root:root VPS_OPT PHP_VERSION
  if cmp -s "$new" "$f"; then
    rm -f "$new"
    return 0
  fi
  bak="$(mktemp)"
  cp -p "$f" "$bak"
  install -m 644 "$new" "$f"
  own root:root "$f"
  rm -f "$new"
  if err="$(nginx_check)" && systemctl reload nginx >>"$VPS_LOG" 2>&1; then
    rm -f "$bak"
    log "phpMyAdmin: blocco nginx aggiornato"
  else
    mv -f "$bak" "$f"
    log "ATTENZIONE: blocco nginx di phpMyAdmin non aggiornato (nginx -t o reload falliti${err:+: $err}), lasciato com'era"
  fi
}

# opt_logrotate — fino alla 1.8.0 crescevano senza limite i log dell'installer e degli script
# (vps-tools.log, vps-installer.log), di msmtp e del pannello (logs/*.log: php-error, sistema).
# I log dei siti hanno il loro file (vps-site-<slug>). Quelli del pannello stanno in una
# cartella di panel: logrotate ci lavora come panel, cosi' un link messo li' non gli fa
# toccare file di root. Il file si riscrive a ogni --tools-only e da vps-panel-install.
opt_logrotate() {
  local m p
  m="$(manifest_path)"
  p="$(jq -r '.panel.path // empty' "$m" 2>/dev/null)" || p=""
  {
    printf '# vps-installer: file generato, non modificarlo a mano\n'
    printf '/var/log/vps-tools.log /var/log/vps-installer.log /var/log/msmtp.log {\n'
    printf '    weekly\n    rotate 8\n    missingok\n    notifempty\n    compress\n    delaycompress\n    copytruncate\n}\n'
    if [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ && "$p" != *..* && -d "$p/logs" ]]; then
      printf '%s/logs/*.log {\n' "$p"
      printf '    su panel panel\n    weekly\n    rotate 8\n    missingok\n    notifempty\n    compress\n    delaycompress\n    copytruncate\n}\n'
    fi
  } | write_file "$LOGROTATE_D/vps" 644 root:root
}

# opt_system_files — la parte di sistema degli script: sudoers del pannello,
# cron, cartelle dei siti e pagina di manutenzione. La chiama anche
# --tools-only: senza, una VPS già installata riceverebbe vps-site ma il
# pannello non avrebbe il permesso di eseguirlo.
opt_system_files() {
  local m tmp
  m="$(manifest_path)"
  if [[ "$(jq -r '.panel != null' "$m")" == true ]]; then
    tmp="$(mktemp)"
    cp "$VPS_TEMPLATES/sudoers-vps-panel" "$tmp"
    if ! visudo -cqf "$tmp"; then
      rm -f "$tmp"
      die "Regole sudoers non valide"
    fi
    install -m 440 "$tmp" "$SUDOERS_D/vps-panel"
    own root:root "$SUDOERS_D/vps-panel"
    rm -f "$tmp"
  else
    rm -f "$SUDOERS_D/vps-panel"
  fi
  if [[ "$(jq -r '.cloudflare.enabled == true' "$m")" == true ]]; then
    install -m 644 "$VPS_TEMPLATES/cron-vps" "$CRON_D/vps"
  else
    rm -f "$CRON_D/vps"
  fi
  install -d -m 750 "$SITES_DIR"
  own "root:$(manifest_group)" "$SITES_DIR"
  install -d -m 700 "$(dirname "$SITES_BACKUPS")" "$SITES_BACKUPS"
  install -d -m 755 "$SITES_WWW/_maintenance"
  install -m 644 "$VPS_TEMPLATES/maintenance.html" "$SITES_WWW/_maintenance/_maintenance.html"
  if ! dpkg -s acl >/dev/null 2>&1; then
    apt_install acl || die "Pacchetto acl non installato"
  fi
  # zip e unzip: li usa il file manager (vps-files zip, unzip, download-zip);
  # rclone: le copie su Google Drive (vps-backup)
  for pkg in zip unzip rclone; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      apt_install "$pkg" || die "Pacchetto $pkg non installato"
    fi
  done
  wpcli_install || log "ATTENZIONE: WP-CLI non installato: WordPress non sarà disponibile finché non riesce"
  if [[ "$(jq -r '.components.redis == true' "$m")" == true ]]; then
    redis_acl_setup || log "ATTENZIONE: Redis con utenti ACL non configurato: WordPress non sarà disponibile (dettagli in $VPS_LOG)"
  fi
  opt_monitor_files
  opt_backup_files
  opt_sites_acl
  opt_panel_pool
  opt_site_pools
  opt_php_timezone
  opt_panel_vhost
  opt_pma_snippet
  opt_logrotate || log "ATTENZIONE: rotazione dei log di sistema e del pannello non configurata"
  # Aggiornamenti automatici: anche Nginx di nginx.org (dalla 1.5.3). Solo sulle
  # macchine che hanno gia' la configurazione dell'installer.
  if [[ -f "${APT_CONF_D:-/etc/apt/apt.conf.d}/52vps-unattended" ]]; then
    install -m 644 "$VPS_TEMPLATES/apt-52vps-unattended" "${APT_CONF_D:-/etc/apt/apt.conf.d}/52vps-unattended"
  fi
}

# opt_sites_acl — Nginx (www-data) legge public/ grazie alle ACL, ma fino alla 1.7.4 tmp/
# non aveva la default ACL: un file caricato (nasce in tmp/, poi spostato in public/) non la
# ereditava e l'originale di un'immagine di WordPress dava 403. Ai siti esistenti si aggiunge
# la default ACL a tmp/ e si rimette l'ACL ai file di public/. Come utente del sito: la
# passata ricorsiva tocca file suoi, e da root seguirebbe i suoi collegamenti. Un sito che
# non riesce non ferma gli altri ne' l'aggiornamento.
opt_sites_acl() {
  local f d slug root
  for f in "$SITES_DIR"/*.json; do
    [[ -f "$f" ]] || continue
    d="$(jq -r '.domain // empty' "$f" 2>/dev/null)" || continue
    slug="$(jq -r '.slug // empty' "$f" 2>/dev/null)" || continue
    if ! valid_domain "$d" || [[ -z "$slug" ]]; then continue; fi
    root="$(site_root "$d")"
    [[ -d "$root/public" && ! -L "$root/public" && -d "$root/tmp" && ! -L "$root/tmp" ]] || continue
    if ! fm_as_site "$slug" "$root" setfacl -m d:u:www-data:rX tmp >>"$VPS_LOG" 2>&1       || ! fm_as_site "$slug" "$root" setfacl -R -m u:www-data:rX -m d:u:www-data:rX public >>"$VPS_LOG" 2>&1; then
      log "ATTENZIONE: ACL di $d non aggiornate (le immagini caricate potrebbero dare 403)"
    fi
  done
  return 0
}

# opt_monitor_files — unità systemd e cartelle di vps-monitor. Il timer resta
# spento finché `vps-monitor config` non riceve enabled:true; in un aggiornamento
# (--tools-only) con la sorveglianza già attiva lo si riabilita.
opt_monitor_files() {
  local u
  for u in vps-monitor.service vps-monitor.timer; do
    install -m 644 "$VPS_TEMPLATES/$u" "$SYSTEMD_DIR/$u"
    own root:root "$SYSTEMD_DIR/$u"
  done
  install -d -m 700 "$MON_DIR" "$MON_STATE_DIR" "$MON_QUEUE"
  systemctl daemon-reload >>"$VPS_LOG" 2>&1 || log "ATTENZIONE: systemctl daemon-reload non riuscito"
  if [[ -f "$MON_CONFIG" && "$(jq -r '.enabled == true' "$MON_CONFIG" 2>/dev/null)" == true ]]; then
    systemctl enable --now vps-monitor.timer >>"$VPS_LOG" 2>&1 || log "ATTENZIONE: timer di vps-monitor non abilitato"
  fi
}

# opt_backup_files — unità systemd, cartelle e configurazione iniziale di vps-backup.
# Il timer resta spento finché `vps-backup config` non riceve enabled:true; in un
# aggiornamento (--tools-only) con il backup già attivo lo si riabilita (il drop-in
# con l'orario scelto sta già in .timer.d e non si tocca). La configurazione
# esistente non si sovrascrive mai.
opt_backup_files() {
  local u d
  for u in vps-backup.service vps-backup.timer; do
    install -m 644 "$VPS_TEMPLATES/$u" "$SYSTEMD_DIR/$u"
    own root:root "$SYSTEMD_DIR/$u"
  done
  install -d -m 700 "$BK_DIR" "$BK_BACKUPS"
  for d in panel sites restore tmp; do
    install -d -m 700 "$BK_BACKUPS/$d"
  done
  if [[ ! -f "$BK_CONFIG" ]]; then
    bk_config_json | write_file "$BK_CONFIG" 600 root:root
  fi
  bk_firewall_install || log "ATTENZIONE: regola del firewall per la porta di autorizzazione di Drive non installata"
  systemctl daemon-reload >>"$VPS_LOG" 2>&1 || log "ATTENZIONE: systemctl daemon-reload non riuscito"
  if [[ "$(jq -r '.enabled == true' "$BK_CONFIG" 2>/dev/null)" == true && -f "${BK_RCLONE_CONF:-$VPS_OPT/secrets/rclone.conf}" ]]; then
    systemctl enable --now vps-backup.timer >>"$VPS_LOG" 2>&1 || log "ATTENZIONE: timer di vps-backup non abilitato"
  fi
}
