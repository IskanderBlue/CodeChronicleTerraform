#!/bin/bash
set -euo pipefail

# COS can boot with a restrictive host firewall (INPUT DROP). Ensure required ingress is allowed.
iptables -C INPUT -p tcp --dport 22 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p tcp --dport 22 -j ACCEPT
iptables -C INPUT -p tcp --dport 443 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p tcp --dport 443 -j ACCEPT

# Drop TCP packets that carry IP options, before the TCP stack sees them.
# CVE-2026-98432 is reached through the IP options of a TCP handshake, and no
# normal client sends IP options.  The fixed kernel (see boot_image) is the
# real fix; this rule is the second defence.  The u32 test reads the IPv4
# header length: more than 5 words means the packet has options.  Dropped
# packets are logged with the prefix "ipopts-drop: " (journalctl -k).
#
# Not fatal: this script runs with set -e, and a missing iptables module must
# not stop the app from starting.
IPOPTS_MATCH=(-p tcp -m u32 --u32 "0>>24&0xF=6:15")
add_raw_rule() {
  iptables -t raw -C PREROUTING "$@" 2>/dev/null || iptables -t raw -I PREROUTING 1 "$@"
}
# DROP first, then LOG at position 1, so LOG sits above DROP.
if ! { add_raw_rule "$${IPOPTS_MATCH[@]}" -j DROP &&
  add_raw_rule "$${IPOPTS_MATCH[@]}" -m limit --limit 6/min -j LOG --log-prefix "ipopts-drop: "; }; then
  echo "WARNING: could not add the IP-options drop rule" >&2
fi

systemctl start docker

METADATA="http://metadata.google.internal/computeMetadata/v1"
TOKEN=""

for i in $(seq 1 10); do
  TOKEN=$(curl -sf -H "Metadata-Flavor: Google" "$METADATA/instance/service-accounts/default/token" | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])" 2>/dev/null) && break
  echo "Waiting for metadata service... (attempt $i)"
  sleep 3
done

if [ -z "$TOKEN" ]; then
  echo "Failed to get access token from metadata service"
  exit 1
fi

fetch_secret() {
  curl -sf \
    -H "Authorization: Bearer $TOKEN" \
    "https://secretmanager.googleapis.com/v1/$1/versions/latest:access" \
    | python3 -c "import sys,json,base64; print(base64.b64decode(json.load(sys.stdin)['payload']['data']).decode(), end='')"
}

mkdir -p /home/codechroniclenet

cat > /home/codechroniclenet/.env <<EOF
GCP_PROJECT_ID=${project_id}
DJANGO_SETTINGS_MODULE=code_chronicle.settings.production
ALLOWED_HOSTS=${allowed_hosts}
EOF

fetch_secret "${secret_names["cf_origin_cert"]}" > /home/codechroniclenet/origin.pem
fetch_secret "${secret_names["cf_origin_key"]}" > /home/codechroniclenet/origin-key.pem
chmod 600 /home/codechroniclenet/origin-key.pem

cd /home/codechroniclenet

cat > deploy-web.sh <<'DEPLOY'
${deploy_script}
DEPLOY
chmod 755 /home/codechroniclenet/deploy-web.sh

cat > refresh-pages.py <<'REFRESH'
${refresh_script}
REFRESH

cat > nginx.conf <<'NGINX'
events {}
http {
    include /etc/nginx/mime.types;
    # Two types blocks in the SAME context add to one map, so this extends
    # mime.types rather than replacing it.  A types block inside a location
    # replaces the map instead, which is how every .png under /static/ came to
    # be served as application/octet-stream, and why no social card drew.
    types {
        application/javascript mjs;
    }
    default_type application/octet-stream;

    # deploy-web.sh writes this file: "upstream django_app", with the port of
    # the live app.
    include /etc/nginx/upstream/django.conf;

    # The page cache.  A crawler asks for the same read page again days later,
    # after the one-hour edge copy has gone, and each request woke the Neon
    # compute.  A hit here runs no Django and reads no row.
    #
    # The app decides what is kept and for how long: it sends X-Accel-Expires
    # only on an anonymous 200 from a read page (web/http_cache.py in the app).
    # proxy_ignore_headers below makes that header the only signal, and with
    # no proxy_cache_valid nothing else is kept.  nginx also keeps nothing that
    # carries Set-Cookie.  refresh-pages.py replaces the pages that change.
    #
    # inactive is longer than the app's 30 days (ORIGIN_CACHE_SECONDS), so an
    # entry expires by its own time and not by disuse.  max_size is far above
    # the ~400 MB the whole free-tier corpus needs.
    proxy_cache_path /var/cache/nginx/pages levels=1:2 keys_zone=pages:10m
                     max_size=1g inactive=31d use_temp_path=off;

    # Only refresh-pages.py, on this machine, can ask for a new copy.  From
    # another address the header does nothing, or anybody could use it to wake
    # the database with each request.
    geo $from_this_vm {
        default 0;
        127.0.0.1 1;
    }
    map "$from_this_vm$http_x_page_refresh" $page_refresh {
        default "";
        "11" 1;
    }

    server {
        listen 80;
        server_name _;
        return 301 https://$host$request_uri;
    }
    # The site has one address.  A second host had its own copy of each page, so
    # the crawlers woke the database two times for one page.  308 is a permanent
    # redirect that keeps the method: a POST stays a POST.
    server {
        listen 443 ssl;
        server_name app.${domain};
        ssl_certificate /etc/nginx/certs/origin.pem;
        ssl_certificate_key /etc/nginx/certs/origin-key.pem;
        return 308 https://www.${domain}$request_uri;
    }
    server {
        listen 443 ssl default_server;
        server_name _;
        ssl_certificate /etc/nginx/certs/origin.pem;
        ssl_certificate_key /etc/nginx/certs/origin-key.pem;
        location /static/ {
            alias /staticfiles/;
            try_files $uri =404;
            access_log off;
            expires 30d;
        }
        location / {
            proxy_pass http://django_app;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto https;
            proxy_redirect off;

            proxy_cache pages;
            # The host is in the key: a page names its own origin in the
            # canonical link, and more than one host can reach this server.
            proxy_cache_key "$scheme$host$request_uri";
            proxy_ignore_headers Cache-Control Expires;
            # A session cookie means a reader the tier gate may treat
            # differently.  Never answer that request from the cache, and
            # never keep its answer.  The edge cache rule uses the same test.
            #
            # A messages cookie holds a notice Django has not shown yet, such
            # as "You have signed out".  A kept page cannot show it.
            # $page_refresh is in the first line only: nginx does not answer
            # from the cache, but it keeps the new answer over the old one.
            proxy_cache_bypass $cookie_sessionid $cookie_messages $page_refresh;
            proxy_no_cache $cookie_sessionid $cookie_messages;
            # Two bots asking for one new page at once cost one render.
            proxy_cache_lock on;
            # If Django or Neon fails, an expired copy is better than an error.
            proxy_cache_use_stale error timeout http_500 http_502 http_503 http_504;
            # HIT, MISS, BYPASS or nothing: shows in curl -I and in the log.
            add_header X-Page-Cache $upstream_cache_status always;
        }
    }
}
NGINX

# The first boot of a VM has no live app yet.  Keep a file that exists: it says
# which port the live app uses.
mkdir -p nginx-upstream
if [ ! -s nginx-upstream/django.conf ]; then
  echo "upstream django_app { server 127.0.0.1:8000; }" > nginx-upstream/django.conf
fi

docker volume create staticfiles >/dev/null
# The page cache.  In a volume, because this script makes a new nginx container,
# and to fill an empty cache takes two hours of database time.
docker volume create page-cache >/dev/null

# Daily off-host encrypted backup of the irreproducible user data.
# CodeChronicle: tasks/complete/security-hardening-rollout.md, B7.
#
# A systemd timer, not cron: Container-Optimized OS ships no crontab for any
# user, including root.  It also belongs to the machine rather than to whoever
# last logged in, which a user crontab would not.
#
# This lives here because startup.sh is what rebuilds the VM.  Units written by
# hand into /etc survive a reboot but not a rebuild, and a schedule lost in a
# rebuild is silent — which is the exact failure the dead-man's switch
# (BACKUP_HEALTHCHECK_URL) exists to catch.
cat > /etc/systemd/system/cc-backup.service <<'UNIT'
[Unit]
Description=CodeChronicle off-host encrypted user-data backup
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/docker exec codechroniclenet-web python manage.py backup_userdata
# The retention purge rides the backup's schedule rather than getting a timer
# of its own.  CodeChronicle's Privacy Policy says a reading record is kept for
# up to two years and then deleted; purge_reading_records does the deleting,
# and until this line nothing called it, so the sentence was a promise with no
# machinery.  Daily is more often than the promise needs, and that is the
# point: the cheapest schedule is the one that already runs.
#
# --apply, because without it the command only reports, which is right for a
# person and useless for a timer.  The retention period is the command's own
# default (730 days), so the promise has one home.
#
# Order matters twice.  It runs AFTER the backup, so a delete always has a
# fresh backup behind it, and systemd stops a Type=oneshot unit at the first
# ExecStart that fails — a backup that did not work is not followed by a
# delete.  And the backup pings BACKUP_HEALTHCHECK_URL from inside
# backup_userdata, so that alarm is already sent before this line runs and a
# purge failure can never redden it.  A backup alarm must mean the backup
# failed; an alarm nobody trusts is worse than none.
#
# A purge failure does leave the UNIT failed, visible in `systemctl status
# cc-backup`.  If that needs watching from off-host, give it its own
# healthchecks.io check (the free tier allows 20; period 1 day, grace 6 h)
# rather than folding it into the backup's.
ExecStart=/usr/bin/docker exec codechroniclenet-web python manage.py purge_reading_records --apply
UNIT

cat > /etc/systemd/system/cc-backup.timer <<'UNIT'
[Unit]
Description=Run the CodeChronicle backup daily

[Timer]
OnCalendar=*-*-* 07:00:00 UTC
# Runs a schedule missed while the VM was down, at the next boot.  It does not
# retry within the same day, so a deploy replacing the container while the
# timer fires costs one backup.
Persistent=true
RandomizedDelaySec=300

[Install]
WantedBy=timers.target
UNIT

# Fills the page cache, and replaces the pages that a deploy changed.  See
# refresh-pages.py.  `journalctl -u cc-pages` shows what it did.
cat > /etc/systemd/system/cc-pages.service <<'UNIT'
[Unit]
Description=Fill and refresh the CodeChronicle page cache
Requires=docker.service
After=docker.service
StartLimitIntervalSec=6h
StartLimitBurst=5

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /home/codechroniclenet/refresh-pages.py --run www.${domain}
Nice=10
Restart=on-failure
RestartSec=15min
UNIT

# Replaces every page before its 30 days end.  Without this, the pages of one
# walk also expire together, and the crawlers fill the cache again one by one.
cat > /etc/systemd/system/cc-pages-all.service <<'UNIT'
[Unit]
Description=Ask for a refresh of every cached CodeChronicle page

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /home/codechroniclenet/refresh-pages.py --request all
UNIT

cat > /etc/systemd/system/cc-pages-all.timer <<'UNIT'
[Unit]
Description=Refresh every cached CodeChronicle page two times a month

[Timer]
OnCalendar=*-*-01,16 07:30:00 UTC
Persistent=true

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable --now cc-backup.timer cc-pages-all.timer

# nginx starts before the app: it answers from the page cache at once, and
# deploy-web.sh tells it which port the app uses.
#
# An exact version and digest, from the stable branch.  The old tag,
# 1.27-alpine, was a branch that nginx no longer fixes, and its last update was
# in April 2025.  1.30.9 fixes CVE-2026-125283, which needs an alias with
# try_files, as /static/ has above.  New faults: nginx.org/en/security_advisories.html
docker rm -f codechroniclenet-nginx 2>/dev/null || true
docker run -d \
  --name codechroniclenet-nginx \
  --restart unless-stopped \
  --network host \
  -v ./nginx.conf:/etc/nginx/nginx.conf:ro \
  -v ./origin.pem:/etc/nginx/certs/origin.pem:ro \
  -v ./origin-key.pem:/etc/nginx/certs/origin-key.pem:ro \
  -v ./nginx-upstream:/etc/nginx/upstream:ro \
  -v staticfiles:/staticfiles:ro \
  -v page-cache:/var/cache/nginx/pages \
  nginx:1.30.9-alpine@sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce

# Last, because it needs nginx and the units above.  If the app already answers,
# there is no outage.  At the end, it starts the page job.
bash /home/codechroniclenet/deploy-web.sh ${app_image}
