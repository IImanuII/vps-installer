bats_require_minimum_version 1.5.0

setup() {
  load test_helper
  # Cartelle di vps-monitor nel tmp del test (calcolate al caricamento delle librerie).
  export MON_DIR="$BATS_TEST_TMPDIR/mon" MON_STATE_DIR="$BATS_TEST_TMPDIR/mon-state"
  export SYSTEMD_DIR="$BATS_TEST_TMPDIR/systemd"
  setup_common
  mkdir -p "$SYSTEMD_DIR"
  make_stub systemctl 'echo "$*" >>"$BATS_TEST_TMPDIR/systemctl.calls"'
  VPS_ROOT="$REPO_ROOT"
  # Mai toccare /etc, /opt/vps/sites ecc. veri: tutto nel tmp del test.
  export SUDOERS_D="$BATS_TEST_TMPDIR/sudoers.d" CRON_D="$BATS_TEST_TMPDIR/cron.d"
  export SITES_DIR="$BATS_TEST_TMPDIR/sites" SITES_BACKUPS="$BATS_TEST_TMPDIR/backups/sites" SITES_WWW="$BATS_TEST_TMPDIR/www"
  export PHP_ETC="$BATS_TEST_TMPDIR/php"
  mkdir -p "$SUDOERS_D" "$CRON_D" "$SITES_WWW"
  make_stub visudo 'exit 0'
  make_stub dpkg 'exit 0'
  # Niente rete né Redis veri: le due funzioni di sistema annotano soltanto la chiamata.
  wpcli_install() { echo wpcli >>"$BATS_TEST_TMPDIR/sys.calls"; }
  redis_acl_setup() { echo acl >>"$BATS_TEST_TMPDIR/sys.calls"; }
}

@test "opt_tools_only rifiuta una macchina mai installata" {
  run opt_tools_only
  [ "$status" -eq 1 ]
  [[ "$output" == *"mai installata"* ]]
}

@test "opt_tools_only ricopia gli script e conserva il manifest" {
  jq -n '{installer_version:"1.0.3", admin_user:"manu", panel:{domain:"p.test", path:"/var/www/p.test", version:"2.1.0"}}' >"$VPS_OPT/manifest.json"
  opt_tools_only
  [ -x "$VPS_OPT/bin/vps-panel-install" ]
  [ -x "$VPS_OPT/bin/vps-panel-update" ]
  [ -f "$VPS_OPT/lib/panel_deploy.sh" ]
  [ -f "$VPS_OPT/templates/github-known-hosts" ]
  [ "$(jq -r .installer_version "$VPS_OPT/manifest.json")" = "$VPS_INSTALLER_VERSION" ]
  [ "$(jq -r .admin_user "$VPS_OPT/manifest.json")" = manu ]
  [ "$(jq -r .panel.version "$VPS_OPT/manifest.json")" = 2.1.0 ]
}

@test "opt_install_files mette vps-panel-install e vps-panel-update nel PATH di sudo" {
  opt_install_files
  local t
  for t in vps-panel-install vps-panel-update; do
    [ -L "$VPS_SBIN/$t" ]
    [ "$(readlink "$VPS_SBIN/$t")" = "$VPS_OPT/bin/$t" ]
    [ -x "$VPS_SBIN/$t" ]
  done
  # idempotente: un secondo giro non fallisce e non annida link
  opt_install_files
  [ "$(readlink "$VPS_SBIN/vps-panel-install")" = "$VPS_OPT/bin/vps-panel-install" ]
}

@test "install.sh e run.sh conoscono --tools-only" {
  grep -q -- '--tools-only' "$REPO_ROOT/install.sh"
  grep -q -- '--tools-only' "$REPO_ROOT/run.sh"
}

sys_setup() {
  jq -n '{panel:{domain:"panel.miosito.it"}, cloudflare:{enabled:true}}' >"$VPS_OPT/manifest.json"
}

@test "opt_system_files: sudoers con vps-site, cron con _prune, cartelle e manutenzione" {
  sys_setup
  opt_system_files
  grep -q '/opt/vps/bin/vps-site' "$SUDOERS_D/vps-panel"
  [ "$(stat -c %a "$SUDOERS_D/vps-panel")" = 440 ]
  grep -q 'vps-site _prune' "$CRON_D/vps"
  [ "$(stat -c %a "$SITES_DIR")" = 750 ]
  [ "$(stat -c %a "$SITES_BACKUPS")" = 700 ]
  grep -q 'manutenzione' "$SITES_WWW/_maintenance/_maintenance.html"
}

@test "opt_system_files senza pannello né Cloudflare toglie sudoers e cron" {
  sys_setup
  echo x >"$SUDOERS_D/vps-panel"
  echo x >"$CRON_D/vps"
  jq -n '{panel:null, cloudflare:{enabled:false}}' >"$VPS_OPT/manifest.json"
  opt_system_files
  [ ! -e "$SUDOERS_D/vps-panel" ]
  [ ! -e "$CRON_D/vps" ]
}

@test "opt_system_files: sudoers non valido non viene installato" {
  sys_setup
  make_stub visudo 'exit 1'
  run opt_system_files
  [ "$status" -ne 0 ]
  [ ! -e "$SUDOERS_D/vps-panel" ]
}

@test "opt_system_files installa acl se manca" {
  sys_setup
  make_stub dpkg 'exit 1'
  make_stub apt-get 'echo "apt-get $*" >>"$BATS_TEST_TMPDIR/apt.calls"'
  opt_system_files
  grep -q 'install .* acl' "$BATS_TEST_TMPDIR/apt.calls"
}

@test "opt_system_files installa zip e unzip se mancano, anche con --tools-only" {
  sys_setup
  make_stub dpkg 'exit 1'
  make_stub apt-get 'echo "apt-get $*" >>"$BATS_TEST_TMPDIR/apt.calls"'
  opt_system_files
  grep -q 'install .* zip' "$BATS_TEST_TMPDIR/apt.calls"
  grep -q 'install .* unzip' "$BATS_TEST_TMPDIR/apt.calls"
}

@test "opt_system_files non reinstalla zip e unzip se ci sono" {
  sys_setup
  make_stub dpkg 'exit 0'
  make_stub apt-get 'echo "apt-get $*" >>"$BATS_TEST_TMPDIR/apt.calls"'
  opt_system_files
  [ ! -e "$BATS_TEST_TMPDIR/apt.calls" ] || ! grep -q 'zip' "$BATS_TEST_TMPDIR/apt.calls"
}

@test "opt_tools_only aggiorna anche sudoers e cron" {
  sys_setup
  declare -f opt_tools_only | grep -q opt_system_files
}

@test "sudoers del pannello: ogni script in tools/ chiamabile dal pannello è elencato" {
  grep -q '/opt/vps/bin/vps-site' "$REPO_ROOT/templates/sudoers-vps-panel"
}

@test "opt_system_files chiama wpcli_install e, con Redis, redis_acl_setup" {
  jq -n '{panel:null, cloudflare:{enabled:false}, components:{redis:true}}' >"$VPS_OPT/manifest.json"
  opt_system_files
  grep -qx wpcli "$BATS_TEST_TMPDIR/sys.calls"
  grep -qx acl "$BATS_TEST_TMPDIR/sys.calls"
}

@test "opt_system_files senza Redis non chiama redis_acl_setup" {
  jq -n '{panel:null, cloudflare:{enabled:false}, components:{redis:false}}' >"$VPS_OPT/manifest.json"
  opt_system_files
  grep -qx wpcli "$BATS_TEST_TMPDIR/sys.calls"
  run ! grep -qx acl "$BATS_TEST_TMPDIR/sys.calls"
}

@test "opt_system_files: WP-CLI non installato non ferma il resto" {
  jq -n '{panel:null, cloudflare:{enabled:false}, components:{redis:true}}' >"$VPS_OPT/manifest.json"
  wpcli_install() { return 1; }
  run opt_system_files
  [ "$status" -eq 0 ]
  [[ "$output" == *"WP-CLI non installato"* ]]
}

@test "opt_system_files: redis_acl_setup che fallisce non ferma --tools-only" {
  jq -n '{panel:null, cloudflare:{enabled:false}, components:{redis:true}}' >"$VPS_OPT/manifest.json"
  redis_acl_setup() { return 1; }
  run opt_system_files
  [ "$status" -eq 0 ]
  [[ "$output" == *"Redis con utenti ACL non configurato"* ]]
}

@test "opt_system_files: unità di vps-monitor, cartelle 700, daemon-reload, timer non abilitato" {
  sys_setup
  opt_system_files
  [ "$(stat -c %a "$SYSTEMD_DIR/vps-monitor.service")" = 644 ]
  [ "$(stat -c %a "$SYSTEMD_DIR/vps-monitor.timer")" = 644 ]
  grep -qxF 'ExecStart=/opt/vps/bin/vps-monitor _run' "$SYSTEMD_DIR/vps-monitor.service"
  grep -qxF 'TimeoutStartSec=55' "$SYSTEMD_DIR/vps-monitor.service"
  grep -qxF 'OnCalendar=*:*:00' "$SYSTEMD_DIR/vps-monitor.timer"
  [ "$(stat -c %a "$MON_DIR")" = 700 ]
  [ "$(stat -c %a "$MON_STATE_DIR")" = 700 ]
  grep -qxF 'daemon-reload' "$BATS_TEST_TMPDIR/systemctl.calls"
  run ! grep -q 'enable' "$BATS_TEST_TMPDIR/systemctl.calls"
}

@test "opt_system_files: configurazione già attiva (aggiornamento) = timer abilitato" {
  sys_setup
  mkdir -p "$MON_DIR"
  echo '{"enabled":true}' >"$MON_DIR/config.json"
  opt_system_files
  grep -qxF 'enable --now vps-monitor.timer' "$BATS_TEST_TMPDIR/systemctl.calls"
}

@test "opt_panel_pool aggiunge /opt/vps/bin a open_basedir, una volta, e ricarica php-fpm" {
  jq -n '{components:{php:"8.4"}, panel:{path:"/var/www/p.test"}}' >"$VPS_OPT/manifest.json"
  export PANEL_POOL_FILE="$BATS_TEST_TMPDIR/panel.conf"
  printf '[panel]\nphp_admin_value[open_basedir] = /var/www/p.test/:%s/phpmyadmin/:%s/manifest.json\n' "$VPS_OPT" "$VPS_OPT" >"$PANEL_POOL_FILE"
  make_stub php-fpm8.4 'echo test >>"$BATS_TEST_TMPDIR/fpm.calls"'
  opt_panel_pool
  grep -qxF "php_admin_value[open_basedir] = /var/www/p.test/:$VPS_OPT/phpmyadmin/:$VPS_OPT/manifest.json:$VPS_OPT/bin/" "$PANEL_POOL_FILE"
  grep -qxF 'reload php8.4-fpm' "$BATS_TEST_TMPDIR/systemctl.calls"
  opt_panel_pool
  [ "$(grep -c '/bin/' "$PANEL_POOL_FILE")" -eq 1 ]
  [ "$(grep -c 'reload' "$BATS_TEST_TMPDIR/systemctl.calls")" -eq 1 ]
}

@test "opt_panel_pool: php-fpm -t fallito lascia il pool com'era; senza pannello non fa nulla" {
  jq -n '{components:{php:"8.4"}, panel:{path:"/var/www/p.test"}}' >"$VPS_OPT/manifest.json"
  export PANEL_POOL_FILE="$BATS_TEST_TMPDIR/panel.conf"
  printf '[panel]\nphp_admin_value[open_basedir] = /var/www/p.test/\n' >"$PANEL_POOL_FILE"
  cp "$PANEL_POOL_FILE" "$BATS_TEST_TMPDIR/prima"
  make_stub php-fpm8.4 'exit 1'
  opt_panel_pool
  cmp -s "$PANEL_POOL_FILE" "$BATS_TEST_TMPDIR/prima"
  jq -n '{components:{php:"8.4"}}' >"$VPS_OPT/manifest.json"
  make_stub php-fpm8.4 'exit 0'
  opt_panel_pool
  cmp -s "$PANEL_POOL_FILE" "$BATS_TEST_TMPDIR/prima"
}

_opt_site_pools_env() {
  jq -n '{components:{php:"8.4"}}' >"$VPS_OPT/manifest.json"
  export PHP_POOL_D="$BATS_TEST_TMPDIR/pool.d"
  mkdir -p "$PHP_POOL_D"
  printf '[site_a]\npm.max_children = 12\nphp_admin_value[session.save_path] = /var/www/a/tmp\n' >"$PHP_POOL_D/site_a.conf"
  printf '[panel]\nphp_admin_value[session.save_path] = /var/www/p/storage\n' >"$PHP_POOL_D/panel.conf"
}

@test "opt_site_pools: la pulizia delle sessioni entra nei pool dei siti, una volta, senza toccare il resto" {
  _opt_site_pools_env
  cp "$PHP_POOL_D/panel.conf" "$BATS_TEST_TMPDIR/panel.prima"
  make_stub php-fpm8.4 'exit 0'
  opt_site_pools
  grep -qxF 'php_value[session.gc_probability] = 1' "$PHP_POOL_D/site_a.conf"
  grep -qxF 'php_value[session.gc_divisor] = 1000' "$PHP_POOL_D/site_a.conf"
  grep -qxF 'pm.max_children = 12' "$PHP_POOL_D/site_a.conf"
  cmp -s "$PHP_POOL_D/panel.conf" "$BATS_TEST_TMPDIR/panel.prima"
  [ "$(grep -c 'reload php8.4-fpm' "$BATS_TEST_TMPDIR/systemctl.calls")" -eq 1 ]
  opt_site_pools
  [ "$(grep -c 'gc_probability' "$PHP_POOL_D/site_a.conf")" -eq 1 ]
  [ "$(grep -c 'reload php8.4-fpm' "$BATS_TEST_TMPDIR/systemctl.calls")" -eq 1 ]
}

@test "opt_site_pools: php-fpm -t fallito rimette i pool com'erano" {
  _opt_site_pools_env
  cp "$PHP_POOL_D/site_a.conf" "$BATS_TEST_TMPDIR/prima"
  make_stub php-fpm8.4 'exit 1'
  opt_site_pools
  cmp -s "$PHP_POOL_D/site_a.conf" "$BATS_TEST_TMPDIR/prima"
}

_opt_php_tz_env() {
  jq -n '{components:{php:"8.4"}}' >"$VPS_OPT/manifest.json"
  export PHP_ETC="$BATS_TEST_TMPDIR/php" ZONEINFO_DIR="$BATS_TEST_TMPDIR/zi"
  mkdir -p "$PHP_ETC/8.4/fpm/conf.d" "$PHP_ETC/8.4/cli/conf.d" "$ZONEINFO_DIR/Europe"
  touch "$ZONEINFO_DIR/Europe/Rome" "$ZONEINFO_DIR/UTC"
  make_stub timedatectl 'echo Europe/Rome'
}

@test "opt_php_timezone: date.timezone uguale al fuso del sistema in fpm e cli, una volta, e ricarica php-fpm" {
  _opt_php_tz_env
  make_stub php-fpm8.4 'exit 0'
  opt_php_timezone
  grep -qxF 'date.timezone = Europe/Rome' "$PHP_ETC/8.4/fpm/conf.d/91-vps-timezone.ini"
  grep -qxF 'date.timezone = Europe/Rome' "$PHP_ETC/8.4/cli/conf.d/91-vps-timezone.ini"
  [ "$(grep -c 'reload php8.4-fpm' "$BATS_TEST_TMPDIR/systemctl.calls")" -eq 1 ]
  opt_php_timezone
  [ "$(grep -c 'reload php8.4-fpm' "$BATS_TEST_TMPDIR/systemctl.calls")" -eq 1 ]
  make_stub timedatectl 'echo UTC'
  opt_php_timezone
  grep -qxF 'date.timezone = UTC' "$PHP_ETC/8.4/fpm/conf.d/91-vps-timezone.ini"
  [ "$(grep -c 'reload php8.4-fpm' "$BATS_TEST_TMPDIR/systemctl.calls")" -eq 2 ]
}

@test "opt_php_timezone: php-fpm -t fallito rimette i file di prima; fuso strano o senza PHP non fa nulla" {
  _opt_php_tz_env
  make_stub php-fpm8.4 'exit 1'
  opt_php_timezone
  [ ! -e "$PHP_ETC/8.4/fpm/conf.d/91-vps-timezone.ini" ]
  [ ! -e "$PHP_ETC/8.4/cli/conf.d/91-vps-timezone.ini" ]
  printf 'date.timezone = UTC\n' >"$PHP_ETC/8.4/fpm/conf.d/91-vps-timezone.ini"
  opt_php_timezone
  grep -qxF 'date.timezone = UTC' "$PHP_ETC/8.4/fpm/conf.d/91-vps-timezone.ini"
  [ ! -e "$PHP_ETC/8.4/cli/conf.d/91-vps-timezone.ini" ]
  rm -f "$PHP_ETC/8.4/fpm/conf.d/91-vps-timezone.ini"
  make_stub php-fpm8.4 'exit 0'
  make_stub timedatectl 'echo ../etc/passwd'
  opt_php_timezone
  [ ! -e "$PHP_ETC/8.4/fpm/conf.d/91-vps-timezone.ini" ]
  make_stub timedatectl 'echo Europe/Rome'
  jq -n '{components:{}}' >"$VPS_OPT/manifest.json"
  opt_php_timezone
  [ ! -e "$PHP_ETC/8.4/fpm/conf.d/91-vps-timezone.ini" ]
  [ ! -e "$BATS_TEST_TMPDIR/systemctl.calls" ] || ! grep -q reload "$BATS_TEST_TMPDIR/systemctl.calls"
}

@test "php_tz_write con il fuso della procedura guidata; il passo PHP e opt_system_files lo usano" {
  _opt_php_tz_env
  php_tz_write 8.4 UTC
  grep -qxF 'date.timezone = UTC' "$PHP_ETC/8.4/cli/conf.d/91-vps-timezone.ini"
  grep -qF 'php_tz_write "$PHP_VERSION"' "$REPO_ROOT/steps/50-php.sh"
  grep -qx '  opt_php_timezone' "$REPO_ROOT/lib/opt.sh"
}

@test "aggiornamenti automatici: anche nginx.org, aggiornati da --tools-only solo se la configurazione c'è già" {
  grep -qF '"origin=nginx,codename=${distro_codename}";' "$REPO_ROOT/templates/apt-52vps-unattended"
  grep -qF '"origin=cloudflared,codename=any";' "$REPO_ROOT/templates/apt-52vps-unattended"
  grep -qF '"origin=deb.sury.org,codename=${distro_codename}";' "$REPO_ROOT/templates/apt-52vps-unattended"
  jq -n '{installer_version:"1.5.2", admin_user:"manu"}' >"$VPS_OPT/manifest.json"
  export APT_CONF_D="$BATS_TEST_TMPDIR/apt.conf.d"
  mkdir -p "$APT_CONF_D"
  opt_system_files
  [ ! -e "$APT_CONF_D/52vps-unattended" ]
  echo vecchio >"$APT_CONF_D/52vps-unattended"
  opt_system_files
  grep -qF 'origin=nginx' "$APT_CONF_D/52vps-unattended"
}

@test "opt_panel_vhost aggiunge fastcgi_read_timeout dopo fastcgi_pass, una volta, e ricarica nginx" {
  jq -n '{panel:{domain:"p.test"}}' >"$VPS_OPT/manifest.json"
  export PANEL_VHOST_FILE="$BATS_TEST_TMPDIR/p.test.conf"
  printf 'server {\n    location ~ \.php$ {\n        include fastcgi_params;\n        fastcgi_pass unix:/run/php/php8.4-fpm-panel.sock;\n    }\n}\n' >"$PANEL_VHOST_FILE"
  make_stub nginx 'echo "nginx $*" >>"$BATS_TEST_TMPDIR/ng.calls"'
  opt_panel_vhost
  [ "$(sed -n 5p "$PANEL_VHOST_FILE")" = "        fastcgi_read_timeout 150s;" ]
  [ "$(sed -n 4p "$PANEL_VHOST_FILE")" = "        fastcgi_pass unix:/run/php/php8.4-fpm-panel.sock;" ]
  grep -qxF 'nginx -t' "$BATS_TEST_TMPDIR/ng.calls"
  grep -qxF 'reload nginx' "$BATS_TEST_TMPDIR/systemctl.calls"
  opt_panel_vhost
  [ "$(grep -c fastcgi_read_timeout "$PANEL_VHOST_FILE")" -eq 1 ]
  [ "$(grep -c 'reload nginx' "$BATS_TEST_TMPDIR/systemctl.calls")" -eq 1 ]
}

@test "opt_panel_vhost: timeout già presente = nessuna modifica né reload; senza pannello non fa nulla" {
  jq -n '{panel:{domain:"p.test"}}' >"$VPS_OPT/manifest.json"
  export PANEL_VHOST_FILE="$BATS_TEST_TMPDIR/p.test.conf"
  printf 'fastcgi_pass unix:/run/php/php8.4-fpm-panel.sock;\nfastcgi_read_timeout 300s;\n' >"$PANEL_VHOST_FILE"
  cp "$PANEL_VHOST_FILE" "$BATS_TEST_TMPDIR/prima"
  make_stub nginx 'exit 0'
  opt_panel_vhost
  cmp -s "$PANEL_VHOST_FILE" "$BATS_TEST_TMPDIR/prima"
  [ ! -e "$BATS_TEST_TMPDIR/systemctl.calls" ]
  printf 'fastcgi_pass unix:/run/php/php8.4-fpm-panel.sock;\n' >"$PANEL_VHOST_FILE"
  cp "$PANEL_VHOST_FILE" "$BATS_TEST_TMPDIR/prima"
  jq -n '{components:{php:"8.4"}}' >"$VPS_OPT/manifest.json"
  opt_panel_vhost
  cmp -s "$PANEL_VHOST_FILE" "$BATS_TEST_TMPDIR/prima"
}

@test "opt_panel_vhost: nginx -t fallito ripristina il vhost e non interrompe" {
  jq -n '{panel:{domain:"p.test"}}' >"$VPS_OPT/manifest.json"
  export PANEL_VHOST_FILE="$BATS_TEST_TMPDIR/p.test.conf"
  printf '    fastcgi_pass unix:/run/php/php8.4-fpm-panel.sock;\n' >"$PANEL_VHOST_FILE"
  cp "$PANEL_VHOST_FILE" "$BATS_TEST_TMPDIR/prima"
  make_stub nginx 'exit 1'
  run opt_panel_vhost
  [ "$status" -eq 0 ]
  cmp -s "$PANEL_VHOST_FILE" "$BATS_TEST_TMPDIR/prima"
  [ ! -e "$BATS_TEST_TMPDIR/systemctl.calls" ]
}

@test "opt_system_files chiama opt_panel_vhost" {
  declare -f opt_system_files | grep -q opt_panel_vhost
}

@test "opt_system_files: vps-backup, unità systemd, cartelle 700 e configurazione iniziale spenta" {
  sys_setup
  export BK_DIR="$BATS_TEST_TMPDIR/bk" BK_BACKUPS="$BATS_TEST_TMPDIR/bkdirs"
  BK_CONFIG="$BK_DIR/config.json"
  opt_system_files
  [ "$(stat -c %a "$SYSTEMD_DIR/vps-backup.service")" = 644 ]
  [ "$(stat -c %a "$SYSTEMD_DIR/vps-backup.timer")" = 644 ]
  grep -qxF 'ExecStart=/opt/vps/bin/vps-backup _run' "$SYSTEMD_DIR/vps-backup.service"
  grep -qxF 'Persistent=true' "$SYSTEMD_DIR/vps-backup.timer"
  [ "$(stat -c %a "$BK_DIR")" = 700 ]
  for d in panel sites restore tmp; do [ "$(stat -c %a "$BK_BACKUPS/$d")" = 700 ]; done
  [ "$(stat -c %a "$BK_CONFIG")" = 600 ]
  jq -e '.enabled == false and .time == "04:00" and (.folder | startswith("Plancia-"))' "$BK_CONFIG"
  run ! grep -q 'enable' "$BATS_TEST_TMPDIR/systemctl.calls"
}

@test "opt_system_files: la configurazione di backup esistente non si tocca; se attiva il timer si riabilita" {
  sys_setup
  export BK_DIR="$BATS_TEST_TMPDIR/bk" BK_BACKUPS="$BATS_TEST_TMPDIR/bkdirs"
  BK_CONFIG="$BK_DIR/config.json"
  mkdir -p "$BK_DIR"
  echo '{"enabled":true,"time":"01:30","folder":"Mia"}' >"$BK_CONFIG"
  mkdir -p "$VPS_OPT/secrets"; echo x >"$VPS_OPT/secrets/rclone.conf"
  opt_system_files
  jq -e '.time == "01:30" and .folder == "Mia"' "$BK_CONFIG"
  grep -qxF 'enable --now vps-backup.timer' "$BATS_TEST_TMPDIR/systemctl.calls"
}

@test "opt_system_files installa rclone se manca" {
  sys_setup
  make_stub dpkg 'exit 1'
  make_stub apt-get 'echo "apt-get $*" >>"$BATS_TEST_TMPDIR/apt.calls"'
  opt_system_files
  grep -q 'install .* rclone' "$BATS_TEST_TMPDIR/apt.calls"
}

@test "il passo Sistema installa rclone per le macchine nuove" {
  grep -q 'apt_install .*rclone' "$REPO_ROOT/steps/10-system.sh" || grep -A2 'apt_install sudo' "$REPO_ROOT/steps/10-system.sh" | grep -q rclone
}

@test "opt_sites_acl: default ACL su tmp/ e ACL ai file di public/, come utente del sito" {
  mkdir -p "$SITES_DIR" "$SITES_WWW/a.it/public" "$SITES_WWW/a.it/tmp"
  jq -n '{domain:"a.it",slug:"site_a_it",state:"active"}' >"$SITES_DIR/a.it.json"
  # registrato ma senza cartelle (sito a meta'): saltato
  jq -n '{domain:"via.it",slug:"site_via_it",state:"error"}' >"$SITES_DIR/via.it.json"
  fm_as_site() { echo "$*" >>"$BATS_TEST_TMPDIR/fm.calls"; }
  opt_sites_acl
  grep -qxF "site_a_it $SITES_WWW/a.it setfacl -m d:u:www-data:rX tmp" "$BATS_TEST_TMPDIR/fm.calls"
  grep -qxF "site_a_it $SITES_WWW/a.it setfacl -R -m u:www-data:rX -m d:u:www-data:rX public" "$BATS_TEST_TMPDIR/fm.calls"
  run ! grep -q via.it "$BATS_TEST_TMPDIR/fm.calls"
}

@test "opt_sites_acl: un sito che fallisce non ferma gli altri ne' l'aggiornamento" {
  mkdir -p "$SITES_DIR" "$SITES_WWW/a.it/public" "$SITES_WWW/a.it/tmp" "$SITES_WWW/b.it/public" "$SITES_WWW/b.it/tmp"
  jq -n '{domain:"a.it",slug:"site_a_it"}' >"$SITES_DIR/a.it.json"
  jq -n '{domain:"b.it",slug:"site_b_it"}' >"$SITES_DIR/b.it.json"
  fm_as_site() { echo "$*" >>"$BATS_TEST_TMPDIR/fm.calls"; [[ "$1" != site_a_it ]]; }
  run opt_sites_acl
  [ "$status" -eq 0 ]
  grep -q "^site_b_it .* public$" "$BATS_TEST_TMPDIR/fm.calls"
  grep -q "ACL di a.it non aggiornate" "$VPS_LOG"
}

@test "opt_system_files ripara le ACL dei siti" {
  sys_setup
  opt_sites_acl() { echo acl-siti >>"$BATS_TEST_TMPDIR/sys.calls"; }
  opt_system_files
  grep -qx acl-siti "$BATS_TEST_TMPDIR/sys.calls"
}

@test "opt_pma_snippet: riscrive panel.d/pma.conf se il modello e' cambiato, nginx -t e reload; uguale = niente" {
  export NGINX_SNIPPETS="$BATS_TEST_TMPDIR/snip"
  mkdir -p "$NGINX_SNIPPETS/panel.d"
  echo vecchio >"$NGINX_SNIPPETS/panel.d/pma.conf"
  make_stub nginx 'echo "nginx $*" >>"$BATS_TEST_TMPDIR/ng.calls"'
  opt_pma_snippet
  grep -q 'limit_req zone=req_limit_per_ip burst=200 nodelay;' "$NGINX_SNIPPETS/panel.d/pma.conf"
  grep -qxF 'nginx -t' "$BATS_TEST_TMPDIR/ng.calls"
  grep -qxF 'reload nginx' "$BATS_TEST_TMPDIR/systemctl.calls"
  : >"$BATS_TEST_TMPDIR/systemctl.calls"
  opt_pma_snippet
  [ ! -s "$BATS_TEST_TMPDIR/systemctl.calls" ]
}

@test "opt_pma_snippet: nginx -t che fallisce = file di prima; senza phpMyAdmin non crea nulla" {
  export NGINX_SNIPPETS="$BATS_TEST_TMPDIR/snip"
  mkdir -p "$NGINX_SNIPPETS/panel.d"
  echo vecchio >"$NGINX_SNIPPETS/panel.d/pma.conf"
  make_stub nginx 'exit 1'
  opt_pma_snippet
  [ "$(cat "$NGINX_SNIPPETS/panel.d/pma.conf")" = vecchio ]
  grep -q 'phpMyAdmin non aggiornato' "$VPS_LOG"
  rm "$NGINX_SNIPPETS/panel.d/pma.conf"
  opt_pma_snippet
  [ ! -e "$NGINX_SNIPPETS/panel.d/pma.conf" ]
}

@test "opt_system_files aggiorna il blocco nginx di phpMyAdmin" {
  sys_setup
  opt_pma_snippet() { echo pma-snippet >>"$BATS_TEST_TMPDIR/sys.calls"; }
  opt_system_files
  grep -qx pma-snippet "$BATS_TEST_TMPDIR/sys.calls"
}

@test "opt_logrotate: log di sistema e del pannello, il pannello come panel" {
  mkdir -p "$BATS_TEST_TMPDIR/www/panel.miosito.it/logs"
  jq -n --arg p "$BATS_TEST_TMPDIR/www/panel.miosito.it" '{panel:{domain:"panel.miosito.it", path:$p}}' >"$VPS_OPT/manifest.json"
  opt_logrotate
  f="$LOGROTATE_D/vps"
  [ "$(stat -c %a "$f")" = 644 ]
  grep -qxF '/var/log/vps-tools.log /var/log/vps-installer.log /var/log/msmtp.log {' "$f"
  grep -qxF "$BATS_TEST_TMPDIR/www/panel.miosito.it/logs/*.log {" "$f"
  [ "$(grep -c 'su panel panel' "$f")" = 1 ]
  [ "$(grep -c 'rotate 8' "$f")" = 2 ]
}

@test "opt_logrotate: senza pannello, o con un percorso strano, solo i log di sistema" {
  jq -n '{}' >"$VPS_OPT/manifest.json"
  opt_logrotate
  grep -qF '/var/log/vps-tools.log' "$LOGROTATE_D/vps"
  ! grep -qF 'su panel' "$LOGROTATE_D/vps" || false
  mkdir -p "$BATS_TEST_TMPDIR/a b/logs"
  jq -n --arg p "$BATS_TEST_TMPDIR/a b" '{panel:{path:$p}}' >"$VPS_OPT/manifest.json"
  opt_logrotate
  ! grep -qF 'su panel' "$LOGROTATE_D/vps" || false
}

@test "opt_system_files scrive anche la rotazione dei log" {
  jq -n '{}' >"$VPS_OPT/manifest.json"
  opt_system_files
  [ -f "$LOGROTATE_D/vps" ]
}

@test "opt: la riga di nginx -t entra nei due messaggi ATTENZIONE" {
  riga='[emerg] unknown directive "foo" in /etc/nginx/vps-custom/a.miosito.it.conf:3'
  make_stub nginx 'echo "nginx: $RIGA" >&2; exit 1'
  export RIGA="$riga"
  jq -n '{panel:{domain:"p.test"}}' >"$VPS_OPT/manifest.json"
  export PANEL_VHOST_FILE="$BATS_TEST_TMPDIR/p.test.conf"
  printf '    fastcgi_pass unix:/run/php/php8.4-fpm-panel.sock;\n' >"$PANEL_VHOST_FILE"
  opt_panel_vhost
  grep -qF "vhost del pannello non aggiornato (nginx -t o reload falliti: $riga)" "$VPS_LOG"
  export NGINX_SNIPPETS="$BATS_TEST_TMPDIR/snip"
  mkdir -p "$NGINX_SNIPPETS/panel.d"
  echo vecchio >"$NGINX_SNIPPETS/panel.d/pma.conf"
  opt_pma_snippet
  grep -qF "blocco nginx di phpMyAdmin non aggiornato (nginx -t o reload falliti: $riga)" "$VPS_LOG"
}
