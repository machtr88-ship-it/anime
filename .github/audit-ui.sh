#!/usr/bin/env bash
# Visual / graphics / transition audit. Runs inside the emulator after audit-runtime.sh.
# For EVERY screen (activity) of the app and under 4 device setups it: opens it, times the open, screenshots it,
# scrolls it and measures dropped frames, detects blank/black screens, checks crashes, and finally checks for memory leaks.
FLAVOR="$1"; OUT=ui-summary.txt; : > $OUT
APK=$(grep -i "$(echo $FLAVOR | tr A-Z a-z)" apks.txt | head -1)
PKG=$(adb shell pm list packages -3 | head -1 | cut -d: -f2 | tr -d '\r')
mkdir -p shots
adb root >/dev/null 2>&1; sleep 3
# animations ON (we want to measure real transitions)
for k in window_animation_scale transition_animation_scale animator_duration_scale; do adb shell settings put global $k 1; done
adb shell setprop log.tag.StrictMode VERBOSE
# list of all screens from the manifest
AAPT=$(find $ANDROID_HOME/build-tools -name aapt2 | sort | tail -1)
$AAPT dump xmltree --file AndroidManifest.xml "$APK" > manifest.tree 2>/dev/null
python3 - "$PKG" <<'PY' > acts.txt
import re,sys
pkg=sys.argv[1]; cur=None; out=[]
for l in open('manifest.tree'):
    m=re.match(r'\s*E: (\S+)',l)
    if m: cur=m.group(1)
    n=re.search(r'android:name\(0x01010003\)="([^"]+)"',l)
    if n and cur=='activity':
        a=n.group(1); a=pkg+a if a.startswith('.') else a
        if '.' not in a: a=pkg+'.'+a
        out.append(a); cur=None
print("\n".join(dict.fromkeys(out)))
PY
echo "Screens found: $(wc -l < acts.txt)" | tee -a $OUT

run_sweep() {   # $1 = config tag
  TAG=$1
  echo "" | tee -a $OUT; echo "######## CONFIG: $TAG ########" | tee -a $OUT
  while read -r ACT; do
    [ -z "$ACT" ] && continue
    SHORT=${ACT##*.}
    adb shell am force-stop $PKG; sleep 1
    adb logcat -c
    adb shell dumpsys gfxinfo $PKG reset >/dev/null 2>&1
    R=$(adb shell am start -W -n "$PKG/$ACT" 2>&1 | tr -d '\r')
    TT=$(echo "$R" | grep -oE "TotalTime: [0-9]+" | grep -oE "[0-9]+")
    ERR=$(echo "$R" | grep -E "Error|Exception|does not exist|Permission Denial" | head -1)
    sleep 3
    adb exec-out screencap -p > shots/${TAG}__${SHORT}.png
    # scroll / swipe through it to produce frames
    for i in 1 2 3 4; do adb shell input swipe 540 1500 540 500 250; sleep 0.4; done
    for i in 1 2; do adb shell input swipe 540 600 540 1500 250; sleep 0.4; done
    adb shell input tap 540 900; sleep 1; adb shell input keyevent KEYCODE_BACK; sleep 1
    G=$(adb shell dumpsys gfxinfo $PKG 2>/dev/null | tr -d '\r')
    TOTAL=$(echo "$G" | grep -E "Total frames rendered" | grep -oE "[0-9]+" | head -1)
    JANK=$(echo "$G" | grep -E "Janky frames:" | head -1 | sed -E 's/.*Janky frames: ([0-9]+) \(([0-9.]+)%\).*/\1 (\2%)/')
    P90=$(echo "$G" | grep -E "90th percentile" | grep -oE "[0-9]+ms")
    P99=$(echo "$G" | grep -E "99th percentile" | grep -oE "[0-9]+ms")
    SLOW=$(echo "$G" | grep -E "Number Slow UI thread|Number Slow issue draw" | tr '\n' ' ')
    CR=$(adb logcat -d | grep -cE "FATAL EXCEPTION|ANR in")
    DAVEY=$(adb logcat -d | grep -cE "Davey!")
    GFXERR=$(adb logcat -d | grep -E "AGSL|RuntimeShader|RenderEffect|SkSL|hwui.*(error|fail)|OpenGL.*error|Shader.*fail" | head -2 | cut -c1-160 | tr '\n' '|')
    printf "%-26s open=%sms frames=%s jank=%s p90=%s p99=%s crash=%s davey=%s %s %s %s\n" "$SHORT" "${TT:-?}" "${TOTAL:-0}" "${JANK:-?}" "${P90:-?}" "${P99:-?}" "$CR" "$DAVEY" "$ERR" "$SLOW" "${GFXERR:+GFX:$GFXERR}" | tee -a $OUT
    [ "$CR" != "0" ] && adb logcat -d | grep -A14 "FATAL EXCEPTION" | head -20 | sed 's/^/      /' | tee -a $OUT
  done < acts.txt
}

# ---- 1) normal phone
run_sweep normal
# ---- 2) dark mode + big font (text overflow, unreadable colors)
adb shell cmd uimode night yes; adb shell settings put system font_scale 1.5
run_sweep dark_bigfont
adb shell cmd uimode night no; adb shell settings put system font_scale 1.0
# ---- 3) small weak-phone screen (cut-off buttons, overlapping)
adb shell wm size 480x854; adb shell wm density 240
run_sweep small_screen
adb shell wm size reset; adb shell wm density reset
# ---- 4) Arabic / right-to-left
adb shell cmd locale set-app-locales $PKG --locales ar 2>&1 | head -2
run_sweep arabic_rtl
adb shell cmd locale set-app-locales $PKG --locales "" >/dev/null 2>&1

# ---- 5) rotation of every screen (landscape layout breaks)
echo "" | tee -a $OUT; echo "######## LANDSCAPE ########" | tee -a $OUT
adb shell settings put system accelerometer_rotation 0
adb shell settings put system user_rotation 1
while read -r ACT; do
  [ -z "$ACT" ] && continue; SHORT=${ACT##*.}
  adb shell am force-stop $PKG; adb logcat -c
  adb shell am start -W -n "$PKG/$ACT" >/dev/null 2>&1; sleep 3
  adb exec-out screencap -p > shots/landscape__${SHORT}.png
  echo "$SHORT crash=$(adb logcat -d | grep -cE 'FATAL EXCEPTION|ANR in')" | tee -a $OUT
done < acts.txt
adb shell settings put system user_rotation 0

# ---- 6) leak test: open/close every screen 6 times, then count live Activities and Views
echo "" | tee -a $OUT; echo "######## LEAK TEST ########" | tee -a $OUT
adb shell am force-stop $PKG
for round in 1 2 3 4 5 6; do
  while read -r ACT; do [ -z "$ACT" ] && continue
    adb shell am start -n "$PKG/$ACT" >/dev/null 2>&1; sleep 1.2; adb shell input keyevent KEYCODE_BACK; sleep 0.5
  done < acts.txt
done
adb shell am start -n "$(head -1 acts.txt | sed "s#^#$PKG/#")" >/dev/null 2>&1; sleep 2
adb shell am send-trim-memory $PKG COMPLETE; sleep 3
adb shell dumpsys meminfo $PKG | grep -E "Views:|Activities:|ViewRootImpl|AppContexts|Native Heap|Java Heap|TOTAL PSS|TOTAL:" | tee -a $OUT
echo "(Activities should be 1-3. A big number = screens never freed = memory leak)" | tee -a $OUT

# ---- 7) analyse screenshots: blank / black / white screens, and build one contact sheet per config
pip install -q pillow >/dev/null 2>&1
python3 - <<'PY' | tee -a $OUT
import glob,os,collections
from PIL import Image,ImageStat,ImageDraw
print("\n######## SCREENSHOT ANALYSIS ########")
bad=[]
files=sorted(glob.glob('shots/*.png'))
for f in files:
    try: im=Image.open(f).convert('RGB')
    except Exception as e: bad.append((f,'unreadable')); continue
    sm=im.resize((120,200)); g=sm.convert('L'); st=ImageStat.Stat(g)
    colors=len(sm.getcolors(100000) or [])
    mean=st.mean[0]; sd=st.stddev[0]
    why=None
    if sd<2.0 and mean<12: why='BLACK screen'
    elif sd<2.0 and mean>243: why='WHITE screen'
    elif sd<2.0: why='SINGLE-COLOR screen (nothing drawn?)'
    elif colors<6: why='almost empty (<6 colors)'
    if why: bad.append((os.path.basename(f),why))
print("screenshots taken:",len(files))
print("suspicious:" if bad else "no blank/black screens found")
for b in bad: print("   ",b[0],"->",b[1])
groups=collections.defaultdict(list)
for f in files: groups[os.path.basename(f).split('__')[0]].append(f)
for tag,fs in groups.items():
    tw,th=240,420; cols=6; rows=(len(fs)+cols-1)//cols
    sheet=Image.new('RGB',(cols*tw,rows*(th+16)),(30,30,30)); d=ImageDraw.Draw(sheet)
    for i,f in enumerate(fs):
        im=Image.open(f).convert('RGB'); im.thumbnail((tw,th))
        x=(i%cols)*tw; y=(i//cols)*(th+16)
        sheet.paste(im,(x,y+16)); d.text((x+2,y+2),os.path.basename(f).split('__')[1][:30].replace('.png',''),fill=(255,255,0))
    sheet.save(f'sheet-{tag}.png')
print("contact sheets:",", ".join(f'sheet-{t}.png' for t in groups))
PY
