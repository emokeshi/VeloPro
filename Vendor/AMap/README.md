# AMap iOS SDK Placement

AMap (Gaode) iOS SDK binaries are not tracked in this repository due to file size and third-party licensing.

- **iOS Simulator**: No AMap SDK is needed. Simulator builds automatically use Apple MapKit.
- **Physical iPhone (`iphoneos`)**: Download the official **AMap iOS 3D Map SDK (NO-IDFA)** from the [AMap Open Platform](https://lbs.amap.com/api/ios-sdk/download) and place the two frameworks here:

```text
Vendor/AMap/
├── MAMapKit.xcframework          # AMap3DMap-NO-IDFA 11.3.300
└── AMapFoundationKit.xcframework # AMapFoundation-NO-IDFA 1.9.5
```

Then set `VELOPRO_AMAP_API_KEY` in `Config/Secrets.xcconfig` (copied from `Config/Secrets.xcconfig.example`).
