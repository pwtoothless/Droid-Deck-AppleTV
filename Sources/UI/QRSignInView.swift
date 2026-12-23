import CoreImage.CIFilterBuiltins
import SwiftUI

struct QRSignInView: View {
    @ObservedObject var vm: AppViewModel

    private let context = CIContext()
    private let filter = CIFilter.qrCodeGenerator()

    var body: some View {
        HStack(spacing: 64) {
            VStack(alignment: .leading, spacing: 20) {
                Text("Sign In to Steam")
                    .font(.largeTitle.bold())
                    .foregroundStyle(DDTheme.textPrimary)

                Text("Open the Steam Mobile App on your phone and scan the QR code to authenticate without typing your password on Apple TV.")
                    .font(.body)
                    .foregroundStyle(DDTheme.textSecondary)
                    .frame(maxWidth: 620, alignment: .leading)

                HStack(spacing: 12) {
                    Circle()
                        .fill(vm.qrChallenge != nil ? DDTheme.openGLTint : DDTheme.warningTint)
                        .frame(width: 12, height: 12)
                    Text(vm.authStatusMessage)
                        .font(.headline)
                        .foregroundStyle(DDTheme.textPrimary)
                }

                if let err = vm.lastError {
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(DDTheme.vulkanTint)
                }

                HStack(spacing: 24) {
                    Button("Generate New QR Code") {
                        vm.startQRLogin()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DDTheme.accent)

                    if vm.account != nil {
                        Button("Sign Out") {
                            Task { await vm.signOut() }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.top, 12)
            }

            Spacer()

            ZStack {
                RoundedRectangle(cornerRadius: 28)
                    .fill(.white)
                    .frame(width: 400, height: 400)
                    .shadow(color: DDTheme.accent.opacity(0.35), radius: 24)

                if let url = vm.qrChallenge?.challengeURL, let img = renderQRCode(from: url) {
                    Image(uiImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 340, height: 340)
                } else {
                    VStack(spacing: 16) {
                        ProgressView()
                            .tint(.black)
                        Text("Press Generate QR Code")
                            .font(.callout)
                            .foregroundStyle(.black.opacity(0.7))
                    }
                }
            }
        }
        .padding(64)
        .onAppear {
            if vm.account == nil && vm.qrChallenge == nil {
                vm.startQRLogin()
            }
        }
    }

    private func renderQRCode(from text: String) -> UIImage? {
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
