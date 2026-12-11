#!/bin/sh
# 測試：把樹莓派的看板直接寫進螢幕
D=/mnt/onboard/.adds/dashboard
if [ -x "$D/fbink" ]; then F="$D/fbink"; else F=/mnt/onboard/.adds/koreader/fbink; fi
O=/mnt/onboard/.adds/dashboard/fbink.txt
URL=$(grep '^URL_BASE=' /mnt/onboard/.adds/dashboard/run.sh | cut -d'"' -f2)
echo "== fetch $URL/dashboard.raw.gz" > $O
wget -q -T 15 -O /tmp/t.raw.gz "$URL/dashboard.raw.gz" >> $O 2>&1; echo "wget exit=$?" >> $O
ls -l /tmp/t.raw.gz >> $O 2>&1
cat /sys/class/graphics/fb0/virtual_size /sys/class/graphics/fb0/stride >> $O 2>&1
gunzip -c /tmp/t.raw.gz > /dev/fb0 2>> $O; echo "write exit=$?" >> $O
$F -v -f -s top=0,left=0,width=1264,height=1680 >> $O 2>&1; echo "refresh exit=$?" >> $O
