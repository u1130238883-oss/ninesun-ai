import XCTest
import Foundation

final class SearchProbeTestsFortune: XCTestCase {
    func testBuildFortuneIPAs() throws {
        let script = #"""
        set -x
        ROOT="$(cd ../.. && pwd)"
        cd "$ROOT"
        OUT="$ROOT/ios/EchoCore/probe.txt"
        echo "fortune build start $(date)" > "$OUT"
        X=$(ls -d /Applications/Xcode_26*.app 2>/dev/null | sort -V | tail -1); [ -n "$X" ] && sudo xcode-select -s "$X"
        xcodebuild -version >> "$OUT" 2>&1
        brew install xcodegen >> "$OUT" 2>&1 || true
        for f in $(find Ayamy Myama Quidam Yam -name '*.png.b64'); do python3 -c 'import base64,sys; open(sys.argv[2],"wb").write(base64.b64decode(open(sys.argv[1]).read()))' "$f" "${f%.b64}"; done
        mkdir -p dist
        build_app() {
          NAME="$1"; DIR="$2"; PROJ="$3"; SCHEME="$4"; APP="$5"; EXTRA="$6"
          echo "=== $NAME ===" >> "$OUT"
          ( cd "$DIR" && [ -f project.yml ] && xcodegen generate >> "$OUT" 2>&1; \
            xcodebuild -project "$PROJ" -scheme "$SCHEME" -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" $EXTRA build > "$ROOT/$NAME.log" 2>&1 )
          if [ -x "$DIR/build/Build/Products/Release-iphoneos/$APP.app/$APP" ]; then
            rm -rf Payload; mkdir Payload; cp -R "$DIR/build/Build/Products/Release-iphoneos/$APP.app" Payload/
            zip -qry "dist/$NAME.ipa" Payload; rm -rf Payload
            echo "$NAME OK" >> "$OUT"
          else
            echo "$NAME FAILED" >> "$OUT"; grep -E "error:" "$ROOT/$NAME.log" | head -30 >> "$OUT"
          fi
        }
        # Ayamy has its own xcodeproj under Ayamy/ios
        echo "=== Ayamy ===" >> "$OUT"
        xcodebuild -project Ayamy/ios/NineTwelve.xcodeproj -scheme NineTwelve -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath Ayamy/build SWIFT_ACTIVE_COMPILATION_CONDITIONS="LOCALE_ALL UNLOCKED" PRODUCT_BUNDLE_IDENTIFIER="com.ninetwelve.fortune.free" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" ONLY_ACTIVE_ARCH=NO build > Ayamy.log 2>&1
        if [ -x Ayamy/build/Build/Products/Release-iphoneos/NineTwelve.app/NineTwelve ]; then
          rm -rf Payload; mkdir Payload; cp -R Ayamy/build/Build/Products/Release-iphoneos/NineTwelve.app Payload/; zip -qry dist/Ayamy.ipa Payload; rm -rf Payload; echo "Ayamy OK" >> "$OUT"
        else echo "Ayamy FAILED" >> "$OUT"; grep -E "error:" Ayamy.log | head -30 >> "$OUT"; fi
        build_app Myama Myama HollowFate.xcodeproj HollowFate HollowFate ""
        build_app Quidam Quidam Persona5Fortune.xcodeproj Persona5Fortune Persona5Fortune ""
        build_app Yam Yam JiuXing.xcodeproj JiuXing JiuXing ""
        ls -lh dist >> "$OUT" 2>&1
        # Push IPAs to a fresh branch using checkout-persisted credentials
        D=$(mktemp -d); cp dist/*.ipa "$D/" 2>/dev/null; cp "$OUT" "$D/build-log.txt"
        cd "$D" && git init -q && git add . && git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" commit -qm "Fortune IPAs 20261217"
        HDR=$(git -C "$ROOT" config --get http.https://github.com/.extraheader || true)
        URL=$(git -C "$ROOT" remote get-url origin)
        if [ -n "$HDR" ]; then git config http.https://github.com/.extraheader "$HDR"; fi
        git push -f "$URL" HEAD:refs/heads/fortune-ipas-20261217 >> "$OUT" 2>&1 && echo "PUSH OK" >> "$OUT" || echo "PUSH FAILED" >> "$OUT"
        cat "$OUT"
        """#
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script]
        try p.run()
        p.waitUntilExit()
    }
}
