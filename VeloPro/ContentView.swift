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
    @State private var isInMemoryAlertPresented: Bool

    init(isInMemoryFallback: Bool = false) {
        self.isInMemoryFallback = isInMemoryFallback
        _isInMemoryAlertPresented = State(initialValue: isInMemoryFallback)
    }

    var body: some View {
        MainTabView()
            .safeAreaInset(edge: .top, spacing: 0) {
                if isInMemoryFallback {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("本地数据库异常，当前处于临时内存模式，新记录重启后将丢失")
                            .font(.footnote.weight(.medium))
                            .lineLimit(2)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(VeloPalette.destructiveRed)
                }
            }
            .alert("本地存储异常", isPresented: $isInMemoryAlertPresented) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("本地数据库异常，当前处于临时内存模式，新记录重启后将丢失。")
            }
    }
}

#Preview {
    ContentView()
        .environment(CyclingSessionManager())
        .environment(RideSettingsStore())
        .modelContainer(for: RideRecord.self, inMemory: true)
}
