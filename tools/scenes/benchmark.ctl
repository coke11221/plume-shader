# Use capture.py without --still. Run one client at a time, with the same
# resolution and render distance. Compare an exposed crown, a forest flight,
# and eight abrupt changes in camera position with full cloud refresh.
command tick unfreeze
command gamemode spectator
command gamerule minecraft:advance_time false
command gamerule minecraft:advance_weather false
command weather clear 99999
time 11300
key f1 tap
tp 36 84 8
look 81 4
sleep 6
wait-for loaded --timeout 80
sleep 4
gpu-passes on
sleep 2
status
bench 7 raw
stats reset
tp 31 84 8
sleep 0.22
tp 36 84 8
sleep 0.22
tp 31 84 8
sleep 0.22
tp 36 84 8
sleep 0.22
tp 31 84 8
sleep 0.22
tp 36 84 8
sleep 0.22
tp 31 84 8
sleep 0.22
tp 36 84 8
sleep 0.35
stats raw
tp 46 84 8
look 90 4
sleep 2
fly 46 84 8 36 84 8 6 4 raw
status
