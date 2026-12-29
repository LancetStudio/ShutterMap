import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct PurchaseOfferView: View {
    @EnvironmentObject private var purchase: PurchaseManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    header
                    features
                    purchaseActions
                }
                .frame(maxWidth: 520)
                .padding(.horizontal, ShutterMapDesign.sheetContentInset)
                .padding(.top, 18)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
            .background(groupedBackground)
            .navigationTitle("完整功能")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 650)
        #endif
    }

    private var groupedBackground: some View {
        ShutterMapDesign.workspaceBackground
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image("BrandMark")
                .resizable()
                .scaledToFit()
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .accessibilityHidden(true)

            VStack(spacing: 5) {
                Text("ShutterMap")
                    .font(.title.bold())
                Text(purchase.statusLabel)
                    .font(.headline)
                    .foregroundStyle(purchase.hasFullAccess ? Color.green : Color.secondary)
            }

            Text(accessDescription)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .accessibilityElement(children: .combine)
    }

    private var accessDescription: String {
        return switch purchase.accessState {
        case .locked:
            L10n.text("14 天内完整使用，试用结束后不会自动扣款。")
        case .trial:
            L10n.text("试用期间可使用全部功能，结束后不会自动扣款。")
        case .trialExpired:
            LocalLocationCapture.isSupported
                ? L10n.text("定位记录、GPX 自动更新和照片与视频位置写入已暂停；已保存的地点和轨迹仍可查看。")
                : L10n.text("照片与视频位置写入已暂停，仍可查看已保存的地点和轨迹。")
        case .revoked:
            L10n.text("购买已退款或撤销，完整功能已停用；已保存的地点和轨迹仍可查看。")
        case .lifetime:
            L10n.text("完整功能已解锁，可在同一 Apple 账户的设备上恢复购买。")
        }
    }

    private var features: some View {
        VStack(spacing: 0) {
            if showsRecordingFeatures {
                featureRow(
                    "全天与连续定位", systemImage: "location.fill",
                    detail: locationFeaturePlatform
                )
                Divider().padding(.leading, 42)
                featureRow(
                    "定时定位并更新 GPX", systemImage: "arrow.triangle.2.circlepath",
                    detail: locationFeaturePlatform
                )
                Divider().padding(.leading, 42)
            }
            featureRow("照片与视频位置写入", systemImage: "photo.on.rectangle.angled")
        }
        .padding(.horizontal, ShutterMapDesign.formContentInset)
        .modifier(TrackSectionCardStyle())
    }

    private var showsRecordingFeatures: Bool {
        #if os(iOS)
        LocalLocationCapture.isSupported
        #else
        true
        #endif
    }

    private var locationFeaturePlatform: String? {
        #if os(macOS)
        "可在 iPhone 上使用"
        #else
        nil
        #endif
    }

    private func featureRow(
        _ title: String, systemImage: String, detail: String? = nil
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.text(title))
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(L10n.text(detail))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
            Spacer(minLength: 0)
            Image(systemName: "checkmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: ShutterMapDesign.formRowHeight)
        .accessibilityElement(children: .combine)
    }

    private var purchaseActions: some View {
        VStack(spacing: 12) {
            if purchase.accessState == .locked {
                Button {
                    Task { await purchase.startTrial() }
                } label: {
                    actionLabel("免费试用 14 天")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(purchase.isLoading)
                .accessibilityIdentifier("purchase.trial")
            }

            if purchase.accessState != .lifetime {
                if purchase.accessState == .trialExpired {
                    lifetimePurchaseButton
                        .buttonStyle(.borderedProminent)
                } else {
                    lifetimePurchaseButton
                        .buttonStyle(.bordered)
                }
            }

            if purchase.hasFullAccess && purchase.accessState == .lifetime {
                Button { dismiss() } label: { actionLabel("完成") }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
            }

            Button {
                Task { await purchase.restorePurchases() }
            } label: {
                Text("恢复购买")
                    .frame(maxWidth: .infinity, minHeight: ShutterMapDesign.compactControlHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .disabled(purchase.isLoading)
            .accessibilityIdentifier("purchase.restore")

            if purchase.isLoading || purchase.isLoadingProducts {
                ProgressView(
                    purchase.isLoading
                        ? L10n.text("正在处理…")
                        : L10n.text("正在载入…")
                )
                    .controlSize(.small)
            }

            if let message = purchase.displayedMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Text("一次购买，可在使用同一 Apple 账户的 iPhone、iPad 和 Mac 上恢复。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var lifetimePurchaseButton: some View {
        Button {
            Task { await purchase.purchaseLifetime() }
        } label: {
            actionLabel(purchase.lifetimeButtonTitle)
        }
        .controlSize(.large)
        .disabled(purchase.isLoading)
        .accessibilityIdentifier("purchase.buy")
    }

    private func actionLabel(_ title: String) -> some View {
        Text(L10n.text(title))
            .fontWeight(.semibold)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
    }
}
