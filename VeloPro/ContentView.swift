//
//  ContentView.swift
//  VeloPro
//
//  Created by Aaron on 11/22/26.
//

import SwiftData
import SwiftUI

struct ContentView: View {
    let isInMemoryFallback: Bool
    let didRecoverFromCorruption: Bool
    @State private var isInMemoryAlertPresented: Bool
    @State private var isCorruptionBannerDismissed = false

    init(
        isInMemoryFallback: Bool = false,
        didRecoverFromCorruption: Bool = false
    ) {
        self.isInMemoryFallback = isInMemoryFallback
        self.didRecoverFromCorruption = didRecoverFromCorruption
        _isInMemoryAlertPresented = State(initialValue: isInMemoryFallback)
    }

    var body: some View {
        MainTabView()
            .safeAreaInset(edge: .top, spacing: 0) {
                if isInMemoryFallback {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("本地存储暂时不可用，当前记录重启后无法保留，请检查存储空间后重试")
                            .font(.footnote.weight(.medium))
                            .lineLimit(2)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(VeloPalette.destructiveRed)
                } else if didRecoverFromCorruption && !isCorruptionBannerDismissed {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("检测到本地数据库异常，已自动备份原库并重建存储；开启云端同步后可下拉恢复历史记录")
                            .font(.footnote.weight(.medium))
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button("关闭") {
                            isCorruptionBannerDismissed = true
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .buttonStyle(.plain)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(VeloPalette.statusAmber)
                }
            }
            .alert("本地存储异常", isPresented: $isInMemoryAlertPresented) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("本地存储暂时不可用，当前记录重启后无法保留，请检查存储空间后重试。")
            }
    }
}

#Preview {
    ContentView()
        .environment(CyclingSessionManager())
        .environment(RideSettingsStore())
        .modelContainer(for: RideRecord.self, inMemory: true)
}
