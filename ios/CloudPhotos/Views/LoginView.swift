import SwiftUI

struct LoginView: View {
    let session: SessionStore
    @State private var server = UserDefaults.standard.string(forKey: "lastServer") ?? ""
    @State private var email = UserDefaults.standard.string(forKey: "lastEmail") ?? ""
    @State private var password = ""
    @State private var error: String?
    @FocusState private var focused: Field?
    enum Field { case server, email, password }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    VStack(spacing: 15) {
                        Image(systemName: "photo.stack.fill")
                            .font(.system(size: 42, weight: .regular))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.blue, .blue.opacity(0.2))
                            .padding(18)
                        Text("Banana Cloud")
                            .font(.largeTitle.bold())
                            .multilineTextAlignment(.center)
                        Text("Sign in to your personal library.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding(.top, 40)

                    VStack(alignment: .leading, spacing: 16) {
                        field("Server", symbol: "externaldrive.connected.to.line.below") {
                            TextField("https://photos.example.com", text: $server)
                                .keyboardType(.URL).textContentType(.URL).focused($focused, equals: .server)
                        }
                        field("Email", symbol: "person") {
                            TextField("you@example.com", text: $email)
                                .keyboardType(.emailAddress).textContentType(.username).focused($focused, equals: .email)
                        }
                        field("Password", symbol: "lock") {
                            SecureField("Password", text: $password)
                                .textContentType(.password).focused($focused, equals: .password)
                                .onSubmit { signIn() }
                        }
                        if let error {
                            Label(error, systemImage: "exclamationmark.circle.fill")
                                .font(.footnote).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        }
                        Button(action: signIn) {
                            HStack {
                                Spacer()
                                if session.isSigningIn { ProgressView().tint(.white) }
                                else { Text("Sign In").fontWeight(.semibold) }
                                Spacer()
                            }.padding(.vertical, 9)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(server.isEmpty || email.isEmpty || password.isEmpty || session.isSigningIn)
                    }
                    Text("Use the account created by your server administrator. For remote access, connect using HTTPS. Local HTTP connections are unencrypted.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28).padding(.bottom, 32)
                .frame(maxWidth: 480).frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
        }
    }

    private func field<Content: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
                content().textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            .padding(15).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 13))
        }
    }

    private func signIn() {
        focused = nil
        error = nil
        Task {
            do { try await session.signIn(server: server, email: email, password: password) }
            catch { self.error = error.localizedDescription }
        }
    }
}
