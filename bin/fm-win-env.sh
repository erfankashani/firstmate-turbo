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
      _fm_sys_git="/c/Program Files/Git"
      _fm_herdr_bin="$_fm_win_home/AppData/Local/Programs/Herdr/bin"
      _fm_agy_bin="$_fm_win_home/AppData/Local/agy/bin"
      _fm_az_bin="/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin"
      _fm_gh_bin="/c/Program Files/GitHub CLI"
      _fm_append=""
      for _fm_d in \
        "$_fm_node_env" \
        "$_fm_node_env/Scripts" \
        "$_fm_node_env/Library/bin" \
        "$_fm_conda_base" \
        "$_fm_conda_base/Scripts" \
        "$_fm_git_root/bin" \
        "$_fm_git_root/usr/bin" \
        "$_fm_sys_git/bin" \
        "$_fm_sys_git/usr/bin" \
        "$_fm_herdr_bin" \
        "$_fm_agy_bin" \
        "$_fm_az_bin" \
        "$_fm_gh_bin" \
        "/c/Windows/System32"
      do
        if [ -d "$_fm_d" ]; then
          case ":$PATH:" in
            *":$_fm_d:"*) ;;
            *) _fm_append="${_fm_append:+$_fm_append:}$_fm_d" ;;
          esac
        fi
      done
      [ -z "$_fm_append" ] || PATH="$PATH:$_fm_append"
      # Beat Microsoft Store's broken WindowsApps/python.exe stub (exit 9009)
      # without shadowing caller-supplied PATH shims when python already works.
      if ! { command -v python >/dev/null 2>&1 && python --version >/dev/null 2>&1; }; then
        for _fm_py_d in "$_fm_conda_base" "$_fm_node_env"; do
          if [ -x "$_fm_py_d/python.exe" ]; then
            PATH="$_fm_py_d:$PATH"
            break
          fi
        done
      fi
      # On Windows hosts, C:\Windows\System32 carries bash.exe (WSL stub),
      # timeout.exe, find.exe, and sort.exe. Place Git Bash's /usr/bin ahead of
      # the first System32 entry while preserving every preceding entry (such as
      # caller test shims at the front of PATH).
      if [ -d /usr/bin ]; then
        _fm_new_path=""
        _fm_usr_placed=0
        _fm_old_ifs=$IFS
        IFS=':'
        for _fm_p in $PATH; do
          [ -n "$_fm_p" ] || continue
          if [ "$_fm_p" = "/usr/bin" ] || [ "$_fm_p" = "/bin" ]; then
            if [ "$_fm_usr_placed" -eq 1 ] && [ "$_fm_p" = "/usr/bin" ]; then
              continue
            fi
            [ "$_fm_p" = "/usr/bin" ] && _fm_usr_placed=1
          fi
          case "$_fm_p" in
            *[Ss]ystem32|*[Ss]ystem32/)
              if [ "$_fm_usr_placed" -eq 0 ]; then
                _fm_new_path="${_fm_new_path:+$_fm_new_path:}/usr/bin"
                _fm_usr_placed=1
              fi
              ;;
          esac
          _fm_new_path="${_fm_new_path:+$_fm_new_path:}$_fm_p"
        done
        IFS=$_fm_old_ifs
        if [ "$_fm_usr_placed" -eq 0 ]; then
          _fm_new_path="/usr/bin${_fm_new_path:+:$_fm_new_path}"
        fi
        PATH=$_fm_new_path
        unset _fm_new_path _fm_usr_placed _fm_old_ifs _fm_p
      fi
      export PATH
      _FM_WIN_ENV_APPLIED=1
      unset _fm_win_home _fm_drive _fm_node_env _fm_conda_base _fm_git_root _fm_sys_git _fm_herdr_bin _fm_agy_bin _fm_az_bin _fm_gh_bin _fm_append _fm_d _fm_py_d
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
    # Conda on Windows ships python.exe without python3.exe, leaving Microsoft
    # Store's broken WindowsApps/python3.exe stub (exit 9009) first for python3.
    if [ "$(type -t python3 2>/dev/null || true)" != function ] \
      && ! { command -v python3 >/dev/null 2>&1 && command python3 --version >/dev/null 2>&1; } \
      && command -v python >/dev/null 2>&1 \
      && command python --version >/dev/null 2>&1; then
      python3() { command python "$@"; }
      export -f python3
    fi
    ;;
esac
