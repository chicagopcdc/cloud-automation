#
# global.enable_admin_tools switches the GEARBOx admin tools on or off, and with them
# the gearbox (matching) deployment. It is on unless explicitly "false".
#
_gearbox_admin_tools_check() {
  local label="$1"
  local manifestJson="$2"
  local expected="$3"
  local manifest actual
  manifest="$(mktemp "$XDG_RUNTIME_DIR/gearbox_admin_tools_XXXXXX.json")"
  echo "$manifestJson" > "$manifest"
  if g3k_admin_tools_enabled "$manifest"; then actual="enabled"; else actual="disabled"; fi
  /bin/rm -f "$manifest"
  [[ "$actual" == "$expected" ]]; because $? "$label -> $expected (got $actual)"
}

test_gearbox_admin_tools_enabled() {
  _gearbox_admin_tools_check "no global block" '{"versions": {"gearbox": "x:1"}}' enabled
  _gearbox_admin_tools_check "key not set" '{"global": {"hostname": "h"}}' enabled
  _gearbox_admin_tools_check "\"true\"" '{"global": {"enable_admin_tools": "true"}}' enabled
  _gearbox_admin_tools_check "empty string" '{"global": {"enable_admin_tools": ""}}' enabled
  _gearbox_admin_tools_check "null" '{"global": {"enable_admin_tools": null}}' enabled
  _gearbox_admin_tools_check "a typo is not \"false\"" '{"global": {"enable_admin_tools": "flase"}}' enabled
  _gearbox_admin_tools_check "boolean true" '{"global": {"enable_admin_tools": true}}' enabled
}

test_gearbox_admin_tools_disabled() {
  _gearbox_admin_tools_check "\"false\"" '{"global": {"enable_admin_tools": "false"}}' disabled
  _gearbox_admin_tools_check "\"False\"" '{"global": {"enable_admin_tools": "False"}}' disabled
  _gearbox_admin_tools_check "\" FALSE \"" '{"global": {"enable_admin_tools": " FALSE "}}' disabled
  _gearbox_admin_tools_check "boolean false" '{"global": {"enable_admin_tools": false}}' disabled
}

_gearbox_irsa_check() {
  local label="$1" manifestJson="$2" expected="$3" manifest actual
  manifest="$(mktemp "$XDG_RUNTIME_DIR/gearbox_irsa_XXXXXX.json")"
  echo "$manifestJson" > "$manifest"
  if g3k_gearbox_irsa_enabled "$manifest"; then actual="on"; else actual="off"; fi
  /bin/rm -f "$manifest"
  [[ "$actual" == "$expected" ]]; because $? "gearbox_irsa $label -> $expected (got $actual)"
}

# off unless explicitly "true"
test_gearbox_irsa_flag() {
  _gearbox_irsa_check "unset" '{"global": {"hostname": "h"}}' off
  _gearbox_irsa_check "no global block" '{"versions": {}}' off
  _gearbox_irsa_check "\"false\"" '{"global": {"gearbox_irsa": "false"}}' off
  _gearbox_irsa_check "empty" '{"global": {"gearbox_irsa": ""}}' off
  _gearbox_irsa_check "typo" '{"global": {"gearbox_irsa": "ture"}}' off
  _gearbox_irsa_check "\"true\"" '{"global": {"gearbox_irsa": "true"}}' on
  _gearbox_irsa_check "\" True \"" '{"global": {"gearbox_irsa": " True "}}' on
  _gearbox_irsa_check "boolean true" '{"global": {"gearbox_irsa": true}}' on
}

shunit_runtest "test_gearbox_irsa_flag" "local,gearbox"
shunit_runtest "test_gearbox_admin_tools_enabled" "local,gearbox"
shunit_runtest "test_gearbox_admin_tools_disabled" "local,gearbox"
