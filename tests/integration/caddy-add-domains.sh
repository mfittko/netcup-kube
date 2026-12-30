#!/usr/bin/env bash
# `dns --add-domains` changes only the host list of the first site. It runs with stubs for caddy and systemctl.
set -euo pipefail
trap 'echo "caddy-add-domains assertion failed at line ${LINENO}" >&2' ERR

# The test writes to /etc/caddy and /usr/local/bin/caddy.
if [[ ! -f /.dockerenv || -e /etc/caddy || -e /usr/local/bin/caddy ]]; then
  echo "Error: this test runs only in a container without Caddy (make test)" >&2
  exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fixture="$(mktemp -d)"
trap 'rm -rf "${fixture:?}" /etc/caddy /usr/local/bin/caddy' EXIT
export STUB_LOG="${fixture}/calls"
export PATH="${fixture}:${PATH}"
caddyfile=/etc/caddy/Caddyfile
mkdir /etc/caddy
echo 'NETCUP_API_KEY="stub-key"' > /etc/caddy/netcup.env

cat > /usr/local/bin/caddy << 'STUB'
#!/usr/bin/env bash
echo "caddy $1 key=${NETCUP_API_KEY:-}" >> "${STUB_LOG}"
[[ $# == 5 && "$1 $2 $3 $4" == "validate --adapter caddyfile --config" && "$5" == /etc/caddy/Caddyfile.* ]] || exit 2
cp -p "$5" "${STUB_LOG}.validated"
case "${STUB_CADDY:-}" in
  fail) exit 1 ;;
  edit) echo '# concurrent edit' >> /etc/caddy/Caddyfile ;;
  interrupt) kill -TERM 0 ;;
esac
STUB
cat > "${fixture}/systemctl" << 'STUB'
#!/usr/bin/env bash
echo "systemctl $* key=${NETCUP_API_KEY:-}" >> "${STUB_LOG}"
[[ "${STUB_RELOAD:-}" != edit ]] || echo '# concurrent edit' >> /etc/caddy/Caddyfile
[[ -z "${STUB_RELOAD:-}" ]]
STUB
chmod +x /usr/local/bin/caddy "${fixture}/systemctl"

content='# Edge proxy {
{
	email ops@example.com # contact {
	servers {
		name "a { b"
		protocols h1 h2
	}
	# end }
}

# first site {
kube.example.com, app.example.com {
	@kube host kube.example.com
	handle @kube {
		basicauth {
			admin $2a$14$stub
		}
		reverse_proxy   http://127.0.0.1:31080
	}
}

other.example.com {
	respond "by hand"
}'

# write_caddyfile <content>: the content has no newline at the end.
write_caddyfile() {
  rm -rf "${caddyfile}" "${caddyfile}.bak"
  printf '%s' "$1" > "${caddyfile}"
  chmod 0640 "${caddyfile}"
  chown 1234:1235 "${caddyfile}"
  : > "${STUB_LOG}"
}

# snapshot [path...]: content, mode, owner, inode and times. The times of the directory show temporary files too.
snapshot() {
  stat -c '%n %a %u:%g %i %y %z' "$@"
  sha256sum /etc/caddy/*
}

add() {
  env DRY_RUN=false DRY_RUN_WRITE_FILES=false CONFIRM=true ./bin/netcup-kube --env-file /dev/null \
    dns --type edge-http "$@" > "${fixture}/output" 2>&1
}

# refuses <text> <dns arguments...>: ends with an error before any change and before any call of a tool.
refuses() {
  local text="$1" before
  shift
  before="$(snapshot /etc/caddy /etc/caddy/*)"
  if add "$@"; then
    echo "Error: accepted $*" >&2
    return 1
  fi
  if ! grep -qF -- "${text}" "${fixture}/output"; then
    echo "Error: refusal of $* lacks '${text}': $(cat "${fixture}/output")" >&2
    return 1
  fi
  [[ "$(snapshot /etc/caddy /etc/caddy/*)" == "${before}" && ! -s "${STUB_LOG}" ]]
}

# has_content <content> [file]: compares every byte, also the missing newline at the end.
has_content() { cmp <(printf '%s' "$1") "${2:-${caddyfile}}"; }

# no_leftover: no temporary file remains.
no_leftover() { [[ -z "$(find /etc/caddy -name 'Caddyfile.*' ! -name Caddyfile.bak)" ]]; }

calls=$'caddy validate key=stub-key\nsystemctl reload caddy key='
want="${content/app.example.com \{/app.example.com, new.example.com, more.example.com \{}"
[[ "${want}" != "${content}" ]]

# Only the host list changes. The separators, the duplicates and the spaces of the option are normalized.
write_caddyfile "${content}"
ACME_EMAIL=ignored@example.com EDGE_UPSTREAM=http://ignored.example.com DASH_HOST=ignored.example.com DASH_ENABLE=true \
  add --add-domains 'new.example.com | kube.example.com, more.example.com,new.example.com'
has_content "${want}"
has_content "${want}" "${STUB_LOG}.validated"
has_content "${content}" "${caddyfile}.bak"
[[ "$(stat -c '%a %u:%g' "${caddyfile}" "${caddyfile}.bak" "${STUB_LOG}.validated" | sort -u)" == '640 1234:1235' ]]
[[ "$(cat "${STUB_LOG}")" == "${calls}" ]]
no_leftover

# The same names again: no file changes, Caddy reloads. A failed reload is an error and changes nothing.
before="$(snapshot /etc/caddy /etc/caddy/*)"
: > "${STUB_LOG}"
add --add-domains=new.example.com,more.example.com
if STUB_RELOAD=fail add --add-domains=new.example.com; then exit 1; fi
grep -q 'A reload needs a running Caddy' "${fixture}/output"
[[ "$(snapshot /etc/caddy /etc/caddy/*)" == "${before}" ]]
[[ "$(cat "${STUB_LOG}")" == $'systemctl reload caddy key=\nsystemctl reload caddy key=' ]]

# Label forms that are accepted: label|label after the change.
for form in 'a.example.com {|a.example.com, new.example.com {' \
  'a.example.com b.example.com {|a.example.com b.example.com, new.example.com {' \
  'a.example.com , b.example.com c.example.com  { |a.example.com , b.example.com c.example.com, new.example.com  { ' \
  $'\ta.example.com\t{\r|\ta.example.com, new.example.com\t{\r'; do
  write_caddyfile "${form%%|*}"$'\n}\n'
  add --add-domains new.example.com
  has_content "${form#*|}"$'\n}\n'
done

# Label forms and global options that are refused. The message names the line.
for label in '(common) {' 'a.example.com:443 {' ':443 {' 'https://a.example.com {' $'a.example.com,\nb.example.com {' \
  'a.example.com { # note' 'a.example.com' 'a.example.com{' 'a.example.com, {' 'a.example.com,,b.example.com {' \
  '*.example.com {' 'A.example.com {' '{$SITE} {' 'a.example.com/path {' 'import common {' '"a.example.com" {' \
  $'{\n} a.example.com {' $'{\n}\n{'; do
  write_caddyfile "# note {"$'\n'"${label}"$'\n}\n'
  line=2
  [[ "${label}" != $'{\n}'* ]] || line=3
  [[ "${label}" != $'{\n}\n{' ]] || line=4
  refuses "Line ${line} of ${caddyfile}" --add-domains new.example.com
done
# Quotes and heredocs over several lines can hide a brace.
for text in $'"\n}\n"' $'`\n}\n`' $'<<END\n}\nEND'; do
  write_caddyfile $'{\nname '"${text}"$'\n}\na.example.com {\n}\n'
  refuses "Line 2 of ${caddyfile}" --add-domains new.example.com
done
for text in '' '# note {' $'{\nservers {\n}\n'; do
  write_caddyfile "${text}"
  refuses 'No site label found' --add-domains new.example.com
done

# Invalid names and options.
write_caddyfile "${content}"
for names in '' ',' 'new.example.com,' ',new.example.com' 'new.example.com,,b.example.com' 'new.example.com||b.example.com' \
  ' new.example.com' 'new.example.com b.example.com' $'new.example.com\nb.example.com' 'new.example.com:443' \
  '*.example.com' 'New.example.com' 'n\303\251w.example.com' 'new..example.com' '-new.example.com' 'https://new.example.com' \
  'new.example.com {' 'new.example.com;id' 'a&b' '/' "$(printf 'a%.0s' {1..64}).example.com"; do
  names="$(printf '%b' "${names}")"
  refuses '--add-domains must be a comma-separated list of lowercase DNS names' --add-domains "${names}"
done
refuses '--add-domains must be' --add-domains
refuses '--dash-host' --add-domains new.example.com --dash-host kube.example.com
refuses '--base-domain' --add-domains new.example.com --base-domain=example.com
refuses 'Cannot use both' --add-domains new.example.com --domains b.example.com
refuses 'only supported with --type edge-http' --add-domains new.example.com --type wildcard
if env DRY_RUN=false CONFIRM=false ./bin/netcup-kube --env-file /dev/null \
  dns --type edge-http --add-domains new.example.com > "${fixture}/output" 2>&1; then exit 1; fi
grep -qF "Refusing: This will change the host list in ${caddyfile} and reload Caddy" "${fixture}/output"
has_content "${content}"
[[ ! -s "${STUB_LOG}" ]]
write_caddyfile $'example.com, *.example.com {\n\ttls {\n\t\tdns netcup {\n\t\t}\n\t}\n}\n'
refuses 'wildcard DNS-01 mode' --add-domains new.example.com
write_caddyfile "${content}"
mv "${caddyfile}" /etc/caddy/target
ln -s target "${caddyfile}"
refuses 'symbolic link' --add-domains new.example.com
rm "${caddyfile}" /etc/caddy/target
refuses 'Caddyfile not found' --add-domains new.example.com

# Both forms of the dry run.
write_caddyfile "${content}"
before="$(snapshot /etc/caddy /etc/caddy/*)"
for write_files in false true; do
  env DRY_RUN=true DRY_RUN_WRITE_FILES="${write_files}" ./bin/netcup-kube --env-file /dev/null \
    dns --type edge-http --add-domains new.example.com > "${fixture}/output" 2>&1
  grep -q 'kube.example.com app.example.com new.example.com' "${fixture}/output"
  [[ "$(snapshot /etc/caddy /etc/caddy/*)" == "${before}" && ! -s "${STUB_LOG}" ]]
done

# A failed validation, a concurrent edit and an interruption leave the live file unchanged and no temporary file.
before="$(snapshot "${caddyfile}")"
if STUB_CADDY=fail add --add-domains new.example.com; then exit 1; fi
grep -q 'Caddy refused the new Caddyfile' "${fixture}/output"
[[ "$(snapshot "${caddyfile}")" == "${before}" && "$(cat "${STUB_LOG}")" == 'caddy validate key=stub-key' ]]
no_leftover
if env DRY_RUN=false CONFIRM=true STUB_CADDY=interrupt setsid -w bash scripts/main.sh \
  dns --type edge-http --add-domains new.example.com > "${fixture}/output" 2>&1; then exit 1; fi
[[ "$(snapshot "${caddyfile}")" == "${before}" && "$(cat "${STUB_LOG}")" == $'caddy validate key=stub-key\ncaddy validate key=stub-key' ]]
no_leftover
: > "${STUB_LOG}"
if STUB_CADDY=edit add --add-domains new.example.com; then exit 1; fi
grep -q 'changed during the run' "${fixture}/output"
has_content "${content}"$'# concurrent edit\n'
[[ "$(cat "${STUB_LOG}")" == 'caddy validate key=stub-key' ]]
no_leftover

# A failed reload puts the previous file back.
write_caddyfile "${content}"
if STUB_RELOAD=fail add --add-domains new.example.com; then exit 1; fi
grep -q 'The previous Caddyfile is back in place. A reload needs a running Caddy' "${fixture}/output"
has_content "${content}"
[[ "$(stat -c '%a %u:%g' "${caddyfile}")" == '640 1234:1235' && "$(cat "${STUB_LOG}")" == "${calls}" ]]
no_leftover

# A concurrent edit during a failed reload stays. The error names the backup.
write_caddyfile "${content}"
if STUB_RELOAD=edit add --add-domains new.example.com,more.example.com; then exit 1; fi
grep -qF "${caddyfile} changed during the reload and was not restored. Compare it with ${caddyfile}.bak" "${fixture}/output"
has_content "${want}"$'# concurrent edit\n'
has_content "${content}" "${caddyfile}.bak"
[[ "$(cat "${STUB_LOG}")" == "${calls}" ]]
no_leftover

# The backup replaces a symbolic link. Its target stays.
write_caddyfile "${content}"
echo 'by hand' > "${fixture}/target"
ln -s "${fixture}/target" "${caddyfile}.bak"
add --add-domains new.example.com
[[ ! -L "${caddyfile}.bak" && "$(cat "${fixture}/target")" == 'by hand' ]]
has_content "${content}" "${caddyfile}.bak"

# A directory in place of the backup stops the command before the live file changes.
write_caddyfile "${content}"
mkdir "${caddyfile}.bak"
if add --add-domains new.example.com; then exit 1; fi
has_content "${content}"
[[ -z "$(ls -A "${caddyfile}.bak")" && "$(cat "${STUB_LOG}")" == 'caddy validate key=stub-key' ]]
no_leftover

echo "  ✓ dns --add-domains changes only the host list"
