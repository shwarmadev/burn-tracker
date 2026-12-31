#!/usr/bin/env bash
# Generic public-readiness scan. Holds no owner names: the owner denylist lives in
# Private/ (Private/scripts/check-private.sh). Findings print as fingerprints only
# ("rule path hash"), never the matched text, so CI logs stay clean. A path that itself
# matches a rule (or holds spaces/control chars) prints as path-sha256:<hash>.
#
#   scripts/public-scan.sh             fail on any finding
#   scripts/public-scan.sh --root DIR  scan every file under DIR with find, never git (an export). Symlinks are
#                                      findings, and DIR must not contain Private/.
# Default root is this repo: tracked files (git ls-files) minus Private/.
# Rules apply to file names and contents. *.png/*.icns are skipped with a printed count
# (the publish gate checks images by hand); every other file is read as raw bytes.
# Exit: 0 clean, 1 findings, 2 usage or read errors (an unreadable file always fails).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
use_find=0
while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      # Never echo the supplied path: it may itself be identifying.
      root="$(cd "$2" 2>/dev/null && pwd -P)" || { echo "public-scan: --root is not a directory (path withheld)" >&2; exit 2; }
      use_find=1; shift ;;
    *) echo "public-scan: unknown argument" >&2; exit 2 ;;
  esac
  shift
done
# Default root that is not its own git checkout (e.g. a plain export) walks with find too.
if [ "$use_find" -eq 0 ] && [ "$(git -C "$root" rev-parse --show-toplevel 2>/dev/null || true)" != "$root" ]; then
  use_find=1
fi
cd "$root"

list="$(mktemp)"
trap 'rm -f "$list"' EXIT
if [ "$use_find" -eq 1 ]; then
  # stderr dropped: find's messages would print paths. Any traversal error fails.
  find . \( -type f -o -type l \) -print0 >"$list" 2>/dev/null || { echo "public-scan: find error (paths withheld), failing" >&2; exit 2; }
  skip_private=0
else
  git ls-files -z >"$list"
  skip_private=1
fi

# Reads the NUL-separated path list, prints "rule shown-path fingerprint" lines.
# Fingerprint = sha256(rule NUL path NUL match) prefix, so every field is unambiguous.
# Exits 3 if any file could not be read.
scan_pl="$(cat <<'PERL'
use strict; use warnings; use Digest::SHA qw(sha256_hex);
my ($list, $skip_private) = @ARGV;
my @rules = (
  ['email',       qr/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/],
  ['ipv4',        qr/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/],
  ['home-path',   qr{/Users/[A-Za-z0-9._-]+}],
  # Whole identifier (com.<handle>.<app>...), so a changed suffix changes the fingerprint.
  ['reverse-dns', qr/(?<![A-Za-z0-9.])com\.[A-Za-z0-9-]+\.[A-Za-z0-9_.-]*/],
  ['uuid',        qr/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/],
  # Login-shaped strings: API keys, tokens and private keys. Only the rule and path print.
  ['anthropic-key', qr/sk-ant-[A-Za-z0-9_-]{20,}/],
  ['openai-key',    qr/(?<![A-Za-z0-9])sk-(?!ant-)(?:proj-)?[A-Za-z0-9_-]{20,}/],
  ['jwt',           qr/eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\./],
  ['github-token',  qr/gh[pousr]_[A-Za-z0-9]{30,}/],
  ['github-pat',    qr/github_pat_[A-Za-z0-9_]{20,}/],
  ['google-key',    qr/AIza[0-9A-Za-z_-]{35}/],
  ['private-key',   qr/-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----/],
  # A sample clone URL on a placeholder account: anyone who registers it serves the clone.
  ['placeholder-repo', qr{github\.com/OWNER/}i],
);
# Reserved values that may appear in public code.
sub allowed {
  my ($rule, $m) = @_; my $l = lc $m;
  return $l =~ /\@example\.(com|org|net)\z/ if $rule eq 'email';
  if ($rule eq 'ipv4') {
    return 1 if grep { $_ > 255 } split /\./, $m;   # not an address (versions etc.)
    return $m eq '0.0.0.0' || $m =~ /^(127\.|192\.0\.2\.|198\.51\.100\.|203\.0\.113\.)/;
  }
  return $m =~ m{^/Users/(Shared|example|user|username)$} if $rule eq 'home-path';
  if ($rule eq 'reverse-dns') {
    # Conductor's app-support folder, a default place CLILocator looks for the Codex CLI
    # (a public third-party app, not an owner identifier). Exact match only.
    return 1 if $l eq 'com.conductor.app';
    # The public managed-preferences domain of the Codex CLI (CodexLoginStore reads it read-only). Exact match only.
    return 1 if $l eq 'com.openai.codex';
    return $l =~ /^com\.(apple|example)\./;
  }
  if ($rule eq 'uuid') {
    # Claude Code's public OAuth client ID (ClaudeAPIClient token refresh). It ships in the
    # Claude Code CLI and is no secret; refresh needs it. Exact match only.
    return 1 if $l eq '9d1c250a-e61b-44d9-88ed-5944d1962f5e';
    return $l =~ /^(.)\1{7}-/;   # fakes: aaaaaaaa-0000-4000-8000-000000000001
  }
  return 0;
}
sub hits {
  my ($text) = @_; my @h;
  for my $r (@rules) {
    my ($id, $re) = @$r;
    while ($text =~ /$re/g) { push @h, [$id, $&] unless allowed($id, $&) }
  }
  return @h;
}
sub show {
  my ($p) = @_;
  return $p if $p =~ m{^[A-Za-z0-9._/+-]+\z} && !hits($p);
  return 'path-sha256:' . substr(sha256_hex($p), 0, 12);
}
my %out;
sub emit {
  my ($rule, $path, $m) = @_;
  $out{"$rule " . show($path) . ' ' . substr(sha256_hex(join "\0", $rule, $path, $m), 0, 16)} = 1;
}
open my $fh, '<', $list or die "public-scan: cannot read the file list\n";
my @paths = do { local $/ = "\0"; <$fh> };
close $fh;
my ($errors, $skipped) = (0, 0);
for my $p (@paths) {
  $p =~ s/\0\z//;   # strip the NUL terminator
  $p =~ s{^\./}{};
  next if $p eq '' || ($skip_private && $p =~ m{^Private/});
  emit($_->[0], $p, "name:$_->[1]") for hits($p);
  if (-l $p) { my $t = readlink $p; emit('symlink', $p, defined $t ? $t : ''); next }
  if ($p =~ /\.(png|icns)\z/i) { $skipped++; next }
  my $data;
  if (open my $f, '<:raw', $p) { local $/; $data = <$f>; close $f }
  if (!defined $data) { $errors++; print STDERR 'public-scan: cannot read ', show($p), "\n"; next }
  emit($_->[0], $p, $_->[1]) for hits($data);
}
print STDERR "public-scan: skipped $skipped image files (*.png, *.icns; checked by hand at publish)\n" if $skipped;
print "$_\n" for sort keys %out;
exit($errors ? 3 : 0);
PERL
)"

findings="$(LC_ALL=C perl -e "$scan_pl" "$list" "$skip_private")" || {
  echo "public-scan: read errors, failing" >&2
  exit 2
}
findings="$(printf '%s\n' "$findings" | sed '/^$/d' | LC_ALL=C sort -u)"
count="$(printf '%s\n' "$findings" | sed '/^$/d' | wc -l | tr -d ' ')"

status=0
if [ "$use_find" -eq 1 ] && [ -e Private ]; then
  echo "public-scan: tree contains Private/, which is never published" >&2
  status=1
fi
if [ "$count" -gt 0 ]; then
  printf '%s\n' "$findings"
  echo "public-scan: $count findings" >&2
  status=1
fi
[ "$status" -eq 0 ] && echo "public-scan: no findings"
exit "$status"
