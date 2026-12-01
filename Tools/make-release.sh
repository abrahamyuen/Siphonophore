#!/bin/zsh
# Builds Siphonophore (Release, ad-hoc signed) and makes a DMG and a zip to share, in Release/.
# Run from the project folder:  zsh Tools/make-release.sh
set -e
cd "${0:A:h}/.."
VERSION=$(grep -m1 'MARKETING_VERSION' Siphonophore.xcodeproj/project.pbxproj | sed 's/.*= \(.*\);/\1/')
xcodebuild -project Siphonophore.xcodeproj -scheme Siphonophore -configuration Release -destination 'generic/platform=macOS' ONLY_ACTIVE_ARCH=NO \
  -derivedDataPath build/ReleaseData build | grep -E "error|BUILD"
APP=build/ReleaseData/Build/Products/Release/Siphonophore.app
codesign --verify --deep --strict "$APP"
mkdir -p Release
STAGE=build/dmg-stage
rm -rf "$STAGE" && mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Siphonophore.app"
ln -s /Applications "$STAGE/Applications"
cp Tools/How-to-open.txt "$STAGE/How to open Siphonophore.txt"
rm -f "Release/Siphonophore-$VERSION.dmg" "Release/Siphonophore-$VERSION.zip"
hdiutil create -quiet -volname "Siphonophore $VERSION" -srcfolder "$STAGE" -format UDZO -fs HFS+ "Release/Siphonophore-$VERSION.dmg"
ZIPSTAGE=build/zip-stage
rm -rf "$ZIPSTAGE" && mkdir -p "$ZIPSTAGE/Siphonophore $VERSION"
ditto "$APP" "$ZIPSTAGE/Siphonophore $VERSION/Siphonophore.app"
cp Tools/How-to-open.txt "$ZIPSTAGE/Siphonophore $VERSION/How to open Siphonophore.txt"
(cd "$ZIPSTAGE" && ditto -c -k --keepParent "Siphonophore $VERSION" "../../Release/Siphonophore-$VERSION.zip")
ls -lh Release
