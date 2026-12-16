# Appended to the generation test fixture by run.sh.
records=(state.json flake.lock generated/flake.lock generated/flake.nix generated/state.json generated/plan.json)
for prior in first update; do
  for boundary in "switching the profile" "${records[@]}" "staging provider records" "backing up state.json and dependency locks"; do
    for edge in before after; do
      (
        echo "CASE $order $prior $edge $boundary"
        repo=$(mktemp -d "$fixture/compare.XXXXXX")
        git clone -q . "$repo"
        cd "$repo"
        git -c protocol.file.allow=always submodule update --init
        "$cli" initialise
        if [[ $prior == update ]]; then "$cli" plan; fi
        git commit -qm 'Record initial files.'
        before=$(readlink -e "$selected" || :)
        echo '{reserved = {uid=10042;userName="reserved";virtualHosts=["taken.test"];};}' >extra.nix
        echo 'new staged file' >unrelated
        git add unrelated
        echo 'work in progress' >>unrelated
        git diff --cached -- unrelated >"$repo/index"
        export HOSTENV_PROVIDER_BACKUP="$repo/backup"
        point="$edge-$boundary"
        status=0
        PUBLICATION_TEST_STOP="$point" "$cli" deploy --environment first || status=$?
        test "$status" = 71
        test ! -e "$fixture/calls"
        git diff --cached -- unrelated | cmp - "$repo/index"
        grep -F 'work in progress' unrelated
        selectedNow=$(readlink -e "$selected" || :)
        switched=no
        if [[ $point == 'after-switching the profile' || ($order == profile && $boundary != 'switching the profile' && $boundary != 'backing up state.json and dependency locks') ]]; then switched=yes; fi
        if [[ $switched == yes ]]; then
          test -n "$selectedNow" && test "$selectedNow" != "$before"
          jq -e '.reserved.uid==10042 and .reserved.virtualHosts==["taken.test"]' "$selected/state.json"
        else test "$selectedNow" = "$before"; fi
        written=yes
        if [[ $point == before-state.json || ($order == profile && ($boundary == 'switching the profile' || $boundary == 'backing up state.json and dependency locks')) ]]; then written=no; fi
        if [[ $written == yes ]]; then jq -e '.reserved.uid==10042 and .reserved.virtualHosts==["taken.test"]' state.json; else git diff --exit-code HEAD -- state.json; fi
        staged=no
        if [[ $point == 'after-staging provider records' || ($order == files && ($boundary == 'switching the profile' || $boundary == 'backing up state.json and dependency locks')) ]]; then staged=yes; fi
        if [[ $staged == yes ]]; then git diff --exit-code -- "${records[@]}"; git show :state.json | jq -e '.reserved.uid==10042'; else git diff --cached --exit-code -- "${records[@]}"; fi
        if [[ $written == no && ($switched == yes || ($point == before-state.json && $order == files)) ]]; then
          reject plan
          grep -F 'lost UID' "$fixture/log"
          git diff --exit-code HEAD -- state.json
          "$cli" recover --confirm
        fi
        "$cli" plan
        test ! -e .hostenv-provider/publication.json
        git diff --cached -- unrelated | cmp - "$repo/index"
        for file in "${records[@]}"; do cmp "$file" "$selected/$file"; git show ":$file" | cmp - "$file"; done
        jq -e '.reserved.uid==10042 and .reserved.virtualHosts==["taken.test"]' "$selected/state.json"
        echo "PASS $order $prior $edge $boundary"
      )
    done
  done
done


sed -i '/^"\$REAL_ENV" "\$@"/a if [[ -e "$TEST_DIR/profile-edit" ]]; then printf "\\n" >>flake.lock; fi' "$fixture/bin/nix-env"
for prior in first update; do
 for caseName in reset edit retry lost backup restore; do
 (
  echo "CASE $order $prior $caseName"
  repo=$(mktemp -d "$fixture/compare.XXXXXX")
  git clone -q . "$repo"
  cd "$repo"
  git -c protocol.file.allow=always submodule update --init
  "$cli" initialise
  if [[ $prior == update ]]; then "$cli" plan; fi
  git commit -qm 'Start the publication.'
  old=$(readlink -e "$selected" || :)
  echo '{reserved = {uid=10042;userName="reserved";virtualHosts=["taken.test"];};}' >extra.nix
  echo 'staged' >unrelated
  git add unrelated
  echo 'working' >>unrelated
  git diff --cached -- unrelated >"$repo/index"
  case $caseName in
    reset)
      "$cli" plan
      git restore --source=HEAD --staged --worktree -- state.json
      reject deploy --environment first
      grep 'lost UID' "$fixture/log"
      git diff --exit-code HEAD -- state.json
      "$cli" recover --confirm ;;
    edit)
      if [[ $order == files ]]; then touch "$fixture/interrupt"; else touch "$fixture/profile-edit"; fi
      reject deploy --environment first
      grep 'concurrent edit to flake.lock' "$fixture/log"
      rm -f "$fixture/interrupt" "$fixture/profile-edit"
      git diff --cached --exit-code HEAD -- flake.lock
      if [[ $prior == update ]]; then git show HEAD:flake.lock >lock; else : >lock; fi
      printf '\n' >>lock
      cmp lock flake.lock
      if [[ $prior == update ]]; then git restore flake.lock; else rm flake.lock; fi ;;
    retry)
      for point in after-state.json before-generated/flake.nix; do
        status=0
        PUBLICATION_TEST_STOP="$point" "$cli" deploy --environment first || status=$?
        test "$status" = 71
        git diff --cached --exit-code HEAD -- state.json
        jq -e '.reserved.uid==10042' state.json
      done
      echo '{}' >extra.nix ;;
    lost)
      touch "$fixture/after-switch"
      reject deploy --environment first
      rm "$fixture/after-switch"
      grep 'lost the profile switch reply' "$fixture/log"
      jq -e '.reserved.uid==10042' "$selected/state.json"
      if [[ $order == profile ]]; then
        git diff --exit-code HEAD -- state.json
        "$cli" recover --confirm
      else cmp state.json "$selected/state.json"; fi ;;
    backup)
      HOSTENV_PROVIDER_BACKUP="$PWD/flake.nix" reject deploy --environment first
      test "$(readlink -e "$selected" || :)" = "$old"
      if [[ $order == profile ]]; then git diff --exit-code HEAD -- state.json; else jq -e '.reserved.uid==10042' state.json; fi ;;
    restore)
      "$cli" plan
      cp flake.lock lock
      echo ' ' >>flake.lock
      git add flake.lock
      git diff --cached >staged
      cp flake.lock edited
      "$cli" restore 1 --confirm
      cmp lock "$selected/flake.lock"
      cmp edited flake.lock
      git diff --cached | cmp - staged
      jq -e '.reserved.uid==10042' "$selected/state.json" ;;
  esac
  test ! -e "$fixture/calls"
  git diff --cached -- unrelated | cmp - "$repo/index"
  grep working unrelated
  "$cli" plan
  jq -e '.reserved.uid==10042 and .reserved.virtualHosts==["taken.test"]' "$selected/state.json"
  test ! -e .hostenv-provider/publication.json
  echo "PASS $order $prior $caseName"
 )
 done
done
