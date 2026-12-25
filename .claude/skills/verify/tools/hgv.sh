#!/bin/zsh
# 隔離的 HiGhostty 測試 App。用法見 ../SKILL.md；狀態都放在 $HGV_DIR（必填，請用暫存目錄）。
set -u
HERE=${0:A:h}; ID=net.mrhihi.highostty.verify
: ${HGV_DIR:?請先 export HGV_DIR=<暫存目錄>}
case $HGV_DIR in /*) ;; *) echo "HGV_DIR 要用絕對路徑" >&2; exit 1;; esac
APP=$HGV_DIR/HGVerify.app; BIN=$APP/Contents/MacOS/highostty
for v in ${(k)parameters[(I)HIGHOSTTY_*]} TMUX; do unset $v; done
export HIGHOSTTY_DATA_DIR=$HGV_DIR/data HIGHOSTTY_SOCKET=$HGV_DIR/data/ctl.sock
export ZDOTDIR=$HGV_DIR/zsh XDG_CONFIG_HOME=$HGV_DIR/xdg TMUX_TMPDIR=$HGV_DIR/tmux

die() { echo "$*" >&2; exit 1; }
# 只認從 $BIN 啟動、不帶參數的行程，不會碰到使用者的 App。
app_pid() { ps axo pid=,args= | while read -r p a; do [[ $a == $BIN ]] && echo $p && return; done; return 1; }
need_pid() { P=$(app_pid) || die "測試 App 沒在執行"; }
window() { need_pid; $HGV_DIR/ui $P wins | awk -v l=$1 '$2==l && $3==1 {print $1; exit}'; }
surfaces() { $BIN ctl tab list | python3 -c 'import json,sys
for w in json.load(sys.stdin)["result"]["windows"]:
    for t in w["tabs"]:
        for s in t["surfaces"]: print(s["id"])'; }

cmd=${1:-}; shift 2>/dev/null
case $cmd in
start) # start <HiGhostty.app>：第一次會複製並重新簽章；之後再 start 沿用同一份資料
  app_pid >/dev/null && die "已經在執行（先 stop 或 quit）"
  mkdir -p $HGV_DIR/{data,zsh,xdg/ghostty,tmux} || exit 1
  for t in ui rec; do [[ $HGV_DIR/$t -nt $HERE/$t.swift ]] || swiftc -O $HERE/$t.swift -o $HGV_DIR/$t || exit 1; done
  if [[ ! -d $APP ]]; then
    [[ -d ${1:-} ]] || die "用法：hgv.sh start <HiGhostty.app>"
    ditto $1 $APP; plist=$APP/Contents/Info.plist
    plutil -replace CFBundleIdentifier -string $ID $plist
    plutil -remove CFBundleDocumentTypes $plist 2>/dev/null
    codesign -f -s - --entitlements $HERE/debug.entitlements $APP 2>/dev/null || die "簽章失敗"
  fi
  [[ -e $HGV_DIR/data/control.json ]] || echo '{"mode":"full"}' > $HGV_DIR/data/control.json
  [[ -e $HGV_DIR/xdg/ghostty/config ]] || echo 'clipboard-write = ask' > $HGV_DIR/xdg/ghostty/config
  [[ -e $HGV_DIR/zsh/.zshrc ]] || print -r -- $'unset HISTFILE\nPS1="hg> "' > $HGV_DIR/zsh/.zshrc
  nohup $BIN > $HGV_DIR/app.log 2>&1 < /dev/null &!
  for i in {1..50}; do $BIN ctl ping --timeout 1000 2>/dev/null | grep -q pong && break; sleep .2; done
  $BIN ctl ping --timeout 1000 | grep -q pong || die "啟動後沒有回應，見 $HGV_DIR/app.log"
  sleep .5; echo "pid $(app_pid) version $(plutil -extract CFBundleShortVersionString raw $APP/Contents/Info.plist)";;
pid) # pid：測試 App 的 pid（給 leaks、sample 用）
  need_pid; echo $P;;
open) # open <目錄>：開頁籤，印出新的 surface id
  need_pid; old=(${(f)"$(surfaces)"}); $BIN --dir ${1:?目錄} || exit 1; s=
  for i in {1..20}; do new=(${(f)"$(surfaces)"}); new=(${new:|old}); s=${new[1]:-}; [[ -n $s ]] && break; sleep .2; done
  [[ -n $s ]] && echo $s || die "頁籤沒有開成";;
ctl) # ctl <指令…>：以第一個 surface 為呼叫者；要指定就設 HGV_SURFACE
  need_pid; export HIGHOSTTY_SURFACE_ID=${HGV_SURFACE:-$(surfaces | head -1)}; exec $BIN ctl "$@";;
ui) # ui wins|dump|front|press <角色> <文字>|key <按鍵> [修飾鍵]
  need_pid; exec $HGV_DIR/ui $P "$@";;
shot) # shot <輸出.png> [dialog]：只截測試視窗（或最上層對話框）
  [[ ${2:-} == dialog ]] && { sleep .5; w=$(window 8); } || w=$(window 0)
  [[ -n $w ]] || die "找不到視窗"; screencapture -x -o -l $w ${1:?輸出檔};;
rec) # rec <秒數> <輸出目錄> <指令…>：錄影開始後執行指令，錄滿秒數才結束
  secs=${1:?秒數}; out=${2:?輸出目錄}; shift 2; w=$(window 0); [[ -n $w ]] || die "找不到視窗"
  [[ ! -e $out ]] || die "$out 已存在"; mkdir -p $out; log=$(mktemp)
  $HGV_DIR/rec $w $secs $out > $log & r=$!
  for i in {1..100}; do grep -q REC $log && break; kill -0 $r 2>/dev/null || break; sleep .05; done
  grep -q REC $log || { cat $log; die "錄影沒有開始"; }
  sleep .3; (( $# )) && "$@"; wait $r; s=$?; tail -1 $log; rm -f $log; exit $s;;
frames) # frames <錄影目錄> <寬:高:x:y>：列出該區域畫面改變的時間點（需要 ffmpeg）
  cd ${1:?目錄} || exit 1; crop=${2:?範圍}
  ffmpeg -v error -pattern_type glob -i '*.png' -vf "crop=$crop,scale=iw/2:ih/2,format=gray" -f rawvideo - | python3 -c '
import sys,glob
w,h=[int(x)//2 for x in sys.argv[1].split(":")[:2]]; n=w*h; d=sys.stdin.buffer.read(); f=sorted(glob.glob("*.png")); prev=None
if len(d)!=n*len(f): sys.exit("畫面大小不符，寬高請用偶數且不要超出視窗")
for i in range(len(f)):
    c=d[i*n:(i+1)*n]
    if prev is None or sum(abs(a-b)>24 for a,b in zip(c,prev))>12: print(f[i],"平均亮度",round(sum(c)/n,1)); prev=c' $crop;;
quit) # quit：結束測試 App，保留資料
  need_pid; kill $P; for i in {1..25}; do app_pid >/dev/null || exit 0; sleep .2; done; die "沒有結束，pid $P";;
stop) # stop：結束並清掉系統裡的痕跡（$HGV_DIR 留著自行刪除）
  if P=$(app_pid); then kill $P; for i in {1..25}; do app_pid >/dev/null || break; sleep .2; done; app_pid >/dev/null && kill -KILL $P; fi
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u $APP >/dev/null 2>&1
  rm -rf ~/Library/{WebKit,Caches,HTTPStorages}/$ID ~/Library/Preferences/$ID.plist ~/Library/"Saved Application State"/$ID.savedState
  echo "已清理；剪貼簿請自行還原";;
*) grep -E '^[a-z]+\) #' $0 | sed 's/^[a-z]*) # /  /';;
esac
