S=/tmp/claude-0/s/754996973918/scratchpad; ST=$S/stock/_build/default/bin/main.exe
python3 $S/edit.py same; for i in 1 2 3; do $S/run.sh warm$i; MARCH_EXE=$ST $S/run.sh swarm$i; done
for i in 1 2 3 4 5; do
  python3 $S/edit.py handler; MARCH_EXE=$ST $S/run.sh handler.stock$i off; $S/run.sh handler.off$i off
  for e in handler leaf wide view lines newlet type addfn; do python3 $S/edit.py $e; $S/run.sh $e.t$i time; done
done
echo TIMEDONE
