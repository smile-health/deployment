#!/usr/bin/env bash
# Bandingkan dua hasil probe-smile-health.sh (before dan after).
# Pemakaian: ops/probe-diff.sh before.jsonl after.jsonl
# Kolom: status berubah, selisih rows, latensi sebelum/sesudah (ms) dan rasio, isi respons (sha) berubah.
# Tanda di kolom FLAG: STATUS (status berbeda), ROWS (jumlah baris berbeda), SLOW (>2x dan >500ms lebih lambat),
# BODY (isi respons berbeda dengan status dan rows sama), NEW/GONE (hanya ada di satu file).
set -euo pipefail
B="${1:?usage: probe-diff.sh before.jsonl after.jsonl}"
A="${2:?usage: probe-diff.sh before.jsonl after.jsonl}"
command -v jq >/dev/null || { echo "jq diperlukan" >&2; exit 2; }

jq -rn --slurpfile b "$B" --slurpfile a "$A" '
  def idx(x): reduce x[] as $r ({}; .[$r.name] = $r);
  (idx($b)) as $B | (idx($a)) as $A
  | ([($B|keys[]), ($A|keys[])] | unique) as $names
  | ["NAME","STATUS","ROWS","MS","RATIO","FLAG"],
    ( $names[] as $n
      | ($B[$n]) as $x | ($A[$n]) as $y
      | if $x == null then [$n,"-> \($y.status)","-> \($y.rows)","-> \($y.ms)","-","NEW"]
        elif $y == null then [$n,"\($x.status) ->","\($x.rows) ->","\($x.ms) ->","-","GONE"]
        else
          ( [ (if $x.status != $y.status then "STATUS" else empty end),
              (if $x.rows != $y.rows then "ROWS" else empty end),
              (if ($y.ms > 500 and $y.ms > 2 * $x.ms) then "SLOW" else empty end),
              (if ($x.status == $y.status and $x.rows == $y.rows and $x.sha != $y.sha) then "BODY" else empty end)
            ] | join(",") ) as $flag
          | [$n,
             (if $x.status == $y.status then "\($x.status)" else "\($x.status) -> \($y.status)" end),
             (if $x.rows == $y.rows then "\($x.rows)" else "\($x.rows) -> \($y.rows)" end),
             "\($x.ms) -> \($y.ms)",
             (if $x.ms > 0 then (($y.ms / $x.ms * 100 | round) / 100 | tostring) + "x" else "-" end),
             (if $flag == "" then "ok" else $flag end)]
        end
      ) | @tsv' | column -t -s $'\t'
