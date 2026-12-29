# dig1.sh LABEL EDIT MODE: a digest run in a private copy mounted at the usual path
S=/tmp/claude-0/s/754996973918/scratchpad; D=$S/par/$1; mkdir -p $D
cp -a $S/w $D/w; cp -a $S/home $D/home
unshare -m bash -c "mount --make-rprivate /; mount --bind $D/w $S/w; mount --bind $D/home $S/home; python3 $S/edit.py $2; $S/run.sh $1 $3"
rm -rf $D
