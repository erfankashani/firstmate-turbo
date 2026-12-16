# shellcheck shell=bash
# Windows runtime PATH and MSYS symlink normalizer for Firstmate + Conda NodeEnv + Git Bash + Azure CLI.
# Idempotent and fork-free no-op on non-Windows POSIX hosts.

case "${OSTYPE:-$(uname -s 2>/dev/null || true)}" in
  msys*|cygwin*|win32*|MINGW*|MSYS*|CYGWIN*)
    case " ${MSYS:-} " in
      *" winsymlinks:"*) ;;
      *) export MSYS="${MSYS:+$MSYS }winsymlinks:sys" ;;
    esac
    export PYTHONUTF8="${PYTHONUTF8:-1}"
    export PYTHONIOENCODING="${PYTHONIOENCODING:-utf-8}"
    export FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS="${FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS:-20}"
    export FM_SESSION_START_TIMEOUT="${FM_SESSION_START_TIMEOUT:-240}"
    if [ "${_FM_WIN_ENV_APPLIED:-0}" != 1 ]; then
      _fm_win_home=${USERPROFILE:-${HOME:-}}
      _fm_win_home=${_fm_win_home//\\//}
      case "$_fm_win_home" in
        [A-Za-z]:/*)
          _fm_drive=${_fm_win_home%%:*}
          _fm_drive=${_fm_drive,,}
          _fm_win_home="/$_fm_drive/${_fm_win_home#?:\/}"
          ;;
      esac
      _fm_node_env=${FM_CONDA_NODE_ENV:-"$_fm_win_home/AppData/Local/miniconda3/envs/NodeEnv"}
      _fm_conda_base=${FM_CONDA_BASE:-"$_fm_win_home/AppData/Local/miniconda3"}
      _fm_git_root="$_fm_win_home/AppData/Local/Programs/Git"
      _fm_herdr_bin="$_fm_win_home/AppData/Local/Programs/Herdr/bin"
      _fm_agy_bin="$_fm_win_home/AppData/Local/agy/bin"
      _fm_az_bin="/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin"
      _fm_gh_bin="/c/Program Files/GitHub CLI"
      _fm_prepend=""
      for _fm_d in \
        "$_fm_node_env" \
        "$_fm_node_env/Scripts" \
        "$_fm_node_env/Library/bin" \
        "$_fm_conda_base" \
        "$_fm_conda_base/Scripts" \
        "$_fm_git_root/bin" \
        "$_fm_git_root/usr/bin" \
        "$_fm_herdr_bin" \
        "$_fm_agy_bin" \
        "$_fm_az_bin" \
        "$_fm_gh_bin" \
        "/c/Windows/System32"
      do
        if [ -d "$_fm_d" ]; then
          case ":$PATH:" in
            *":$_fm_d:"*) ;;
            *) _fm_prepend="${_fm_prepend:+$_fm_prepend:}$_fm_d" ;;
          esac
        fi
      done
      [ -z "$_fm_prepend" ] || PATH="$_fm_prepend:$PATH"
      # On Windows hosts with WSL installed (including GitHub Actions windows-latest),
      # C:\Windows\System32\bash.exe is the WSL stub and can precede Git Bash on PATH.
      # Ensure Git Bash's /usr/bin always comes first so `bash`, `find`, and `sort`
      # resolve to MSYS2/Git Bash rather than System32.
      if [ -d /usr/bin ]; then
        case "$(command -v bash 2>/dev/null || true)" in
          /usr/bin/bash|/usr/bin/bash.exe) ;;
          *) PATH="/usr/bin:$PATH" ;;
        esac
      fi
      export PATH
      _FM_WIN_ENV_APPLIED=1
      unset _fm_win_home _fm_drive _fm_node_env _fm_conda_base _fm_git_root _fm_herdr_bin _fm_agy_bin _fm_az_bin _fm_gh_bin _fm_prepend _fm_d
    fi
    # Native Windows jq.exe writes CRLF (\r\n) by default, which breaks exact
    # Bash string/integer checks (e.g. [ "$TERM_REASON" != "NO_TOOL_CALL" ]).
    # -b forces LF-only stdout while preserving jq's exit code; export -f
    # propagates it to every child bash script in the fleet.
    if [ "$(type -t jq 2>/dev/null || true)" != function ] \
      && command -v jq >/dev/null 2>&1 \
      && command jq -b -n 1 >/dev/null 2>&1; then
      jq() { command jq -b "$@"; }
      export -f jq
    fi
    ;;
esac
