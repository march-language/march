S=/tmp/claude-0/s/754996973918/scratchpad
python3 $S/edit.py same; for i in 1 2 3; do $S/run.sh warm$i; done
for i in 1 2 3 4 5; do python3 $S/edit.py handler; $S/run.sh handler.ch$i chain; done
printf '%s\n' "same same digest" "addfn addfn digest" "handler handler digest" | xargs -P 3 -L 1 bash $S/dig1.sh
echo CHDONE
