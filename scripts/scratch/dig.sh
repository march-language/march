S=/tmp/claude-0/s/754996973918/scratchpad
python3 $S/edit.py same; for i in 1 2 3; do $S/run.sh warm$i; done
printf '%s\n' "same same dump" "same2 same digest" "handler handler dump" "leaf leaf digest" "wide wide digest" "view view digest" "lines lines digest" "newlet newlet digest" "type type digest" "addfn addfn digest" | xargs -P 3 -L 1 bash $S/dig1.sh
echo DIGDONE
