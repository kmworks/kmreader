//
// LoginView.swift
//
//

import Foundation
import SwiftUI

struct LoginView: View {
  let authViewModel: AuthViewModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isLoggedInV2") private var isLoggedIn: Bool = false
  @State private var serverURLText: String = ""
  @State private var usesHTTPS = true
  @State private var usernameText: String = ""
  @State private var password = ""
  @State private var confirmPassword = ""
  @State private var apiKey = ""
  @State private var instanceName = ""
  @State private var customHeaders: [CustomHTTPHeader] = []
  @State private var showsCustomHeaders = false
  @State private var autoCreateApiKey = true
  @State private var loginErrorMessage: String?
  @State private var authMethod: AuthenticationMethod = .basicAuth
  @State private var probeState: ProbeState = .idle
  @State private var probeAttempt = 0
  @FocusState private var focusedField: LoginField?

  var body: some View {
    ScrollView {
      VStack(spacing: 32) {
        headerSection
        formSection
      }
      .padding(16)
      #if os(tvOS)
        .frame(maxWidth: 800)
      #else
        .frame(maxWidth: 520)
      #endif
    }
    .task {
      let stored = current.serverURL.isEmpty ? "https://demo.komga.org" : current.serverURL
      if !absorbSchemePrefix(from: stored) {
        serverURLText = stored
      }
      usernameText = current.username
      await loadSavedCustomHeaders(for: stored)
    }
    .task(id: probeKey) {
      await probeClaimStatus()
    }
    .onChange(of: scenePhase) { _, phase in
      // The way to the server may have opened outside the app: local network
      // permission, VPN, Wi-Fi.
      if phase == .active {
        retryFailedProbe()
      }
    }
  }

  /// Re-probe when the address or its custom headers change; headers may
  /// be what makes the server reachable at all (authenticating proxy).
  /// The attempt repeats a failed probe of the same address.
  private var probeKey: ProbeKey {
    ProbeKey(
      url: serverURL,
      headers: CustomHTTPHeader.normalized(customHeaders),
      attempt: probeAttempt
    )
  }

  /// Re-logging into a saved address keeps its stored headers so the probe can
  /// reach an authenticating proxy and saving does not wipe them. Protected
  /// servers stay hidden unless they have already been revealed.
  private func loadSavedCustomHeaders(for urlString: String) async {
    let normalized = Current.normalizeServerURL(urlString)
    guard !normalized.isEmpty,
      let database = await DatabaseOperator.databaseIfConfigured(),
      let instances = try? await database.fetchServerDisplayItems(
        includeProtected: AppConfig.showProtectedServers)
    else { return }
    let candidates = instances.compactMap { instance -> (username: String, headers: [CustomHTTPHeader])? in
      guard
        let saved = instance.endpoints.first(where: {
          $0.normalizedURL == normalized && !$0.customHeaders.isEmpty
        })
      else { return nil }
      return (instance.username, saved.customHeaders)
    }
    let matched = candidates.first(where: { $0.username == current.username }) ?? candidates.first
    guard let headers = matched?.headers else { return }
    customHeaders = headers
    showsCustomHeaders = true
  }

  private var serverURL: String {
    "\(usesHTTPS ? "https" : "http")://\(serverURLText.trimmingCharacters(in: .whitespacesAndNewlines))"
  }

  /// The address being signed in to, pairing the URL with its custom headers.
  private var endpoint: ServerEndpoint {
    ServerEndpoint(url: serverURL, customHeaders: customHeaders)
  }

  private var isFormValid: Bool {
    guard !serverURLText.isEmpty else { return false }
    switch probeState {
    case .unclaimed:
      return isValidEmail(usernameText) && !password.isEmpty && password == confirmPassword
    case .claimed:
      switch authMethod {
      case .basicAuth:
        return !usernameText.isEmpty && !password.isEmpty
      case .apiKey:
        return !apiKey.isEmpty
      }
    case .idle, .probing, .failed:
      return false
    }
  }

  private func isValidEmail(_ email: String) -> Bool {
    email.wholeMatch(of: /^[^\s@]+@[^\s@]+\.[^\s@]+$/) != nil
  }

  // The field holds host[:port][/path] only; pasted full URLs donate their scheme to the toggle.
  @discardableResult
  private func absorbSchemePrefix(from text: String) -> Bool {
    for (prefix, secure) in [("https://", true), ("http://", false)] {
      if text.hasPrefix(prefix) {
        usesHTTPS = secure
        serverURLText = String(text.dropFirst(prefix.count))
        return true
      }
    }
    return false
  }

  private func probeClaimStatus() async {
    let endpoint = endpoint
    guard isCompleteServerURL(endpoint.normalizedURL) else {
      probeState = .idle
      return
    }
    probeState = .probing
    try? await Task.sleep(for: .milliseconds(500))
    guard !Task.isCancelled else { return }
    let result: ProbeState
    do {
      let status = try await AuthService.probeClaimStatus(endpoint: endpoint)
      result = status.isClaimed ? .claimed : .unclaimed
    } catch {
      // Unreachable or non-Komga servers get no form, just the failure hint
      result = .failed
    }
    // A cancelled probe says nothing about the address entered since
    guard !Task.isCancelled else { return }
    probeState = result
  }

  private func retryFailedProbe() {
    guard probeState == .failed else { return }
    probeAttempt += 1
  }

  // Partial input while typing must not fire requests; only a parseable host is probeable.
  private func isCompleteServerURL(_ string: String) -> Bool {
    guard let host = URLComponents(string: string)?.host else { return false }
    return !host.isEmpty
  }

  private func login() {
    let endpoint = endpoint
    Task {
      setLoginErrorMessage(nil)
      let trimmedName = instanceName.trimmingCharacters(in: .whitespacesAndNewlines)
      let displayName = trimmedName.isEmpty ? nil : trimmedName

      do {
        if probeState == .unclaimed {
          _ = try await AuthService.claimServer(
            endpoint: endpoint, email: usernameText, password: password)
          try await authViewModel.login(
            username: usernameText,
            password: password,
            endpoint: endpoint,
            displayName: displayName,
            autoCreateApiKey: autoCreateApiKey
          )
        } else {
          switch authMethod {
          case .basicAuth:
            try await authViewModel.login(
              username: usernameText,
              password: password,
              endpoint: endpoint,
              displayName: displayName,
              autoCreateApiKey: autoCreateApiKey
            )
          case .apiKey:
            try await authViewModel.loginWithAPIKey(
              apiKey: apiKey,
              endpoint: endpoint,
              displayName: displayName
            )
          }
        }
        dismiss()
      } catch {
        setLoginErrorMessage(formattedErrorMessage(from: error))
      }
    }
  }

  private var headerSection: some View {
    VStack(spacing: 12) {
      Image("Komga")
        .resizable()
        .aspectRatio(contentMode: .fit)
        .frame(height: 72)

      Text(String(localized: "Sign in to Komga"))
        .font(.largeTitle.weight(.bold))
        .foregroundStyle(.primary)

      Text(String(localized: "Enter the credentials you use to access your Komga server."))
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 12)
    }
  }

  private var formSection: some View {
    VStack(spacing: 20) {
      serverURLField
      customHeadersSection

      switch probeState {
      case .idle:
        EmptyView()
      case .probing:
        HStack(spacing: 8) {
          ProgressView()
            .controlSize(.small)
          Text(String(localized: "Checking server…"))
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
      case .failed:
        VStack(spacing: 16) {
          errorHint(
            String(localized: "Could not connect to a Komga server. Check the address and try again.")
          )
          Button {
            retryFailedProbe()
          } label: {
            Label(String(localized: "Retry"), systemImage: AppIcon.refresh)
          }
          .adaptiveButtonStyle(.bordered)
        }
        .transition(.opacity)
      case .claimed, .unclaimed:
        revealedForm
          .transition(.opacity)
      }
    }
    .animation(.appCurve(), value: authMethod)
    .animation(.appCurve(0.2), value: loginErrorMessage)
    .animation(.appCurve(0.2), value: probeState)
  }

  private var serverURLField: some View {
    FieldContainer(
      title: "Server URL",
      systemImage: "server.rack",
      containerBackground: fieldBackgroundColor
    ) {
      HStack(spacing: 8) {
        Text(usesHTTPS ? "https://" : "http://")
          .foregroundStyle(.secondary)
          .id(usesHTTPS)
          .transition(.opacity)
        TextField(String(localized: "Enter your server URL"), text: $serverURLText)
          .textContentType(.URL)
          #if os(iOS) || os(tvOS)
            .autocapitalization(.none)
            .keyboardType(.URL)
          #endif
          .autocorrectionDisabled()
          .focused($focusedField, equals: .serverURL)
          .onSubmit { advanceFocus(from: .serverURL) }
          .onChange(of: serverURLText) { _, newValue in
            setLoginErrorMessage(nil)
            absorbSchemePrefix(from: newValue)
          }
        Button {
          usesHTTPS.toggle()
        } label: {
          Image(systemName: usesHTTPS ? "lock.fill" : "lock.open.fill")
            .foregroundStyle(usesHTTPS ? .green : .orange)
            .contentTransition(.symbolEffect(.replace))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(usesHTTPS ? "HTTPS" : "HTTP")
      }
      .animation(.appCurve(0.15), value: usesHTTPS)
    }
  }

  private var customHeadersSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Button {
        withAnimation(.appCurve(0.2)) {
          showsCustomHeaders.toggle()
        }
      } label: {
        HStack(spacing: 6) {
          Image(systemName: showsCustomHeaders ? "chevron.down" : "chevron.right")
            .font(.caption)
          Text(String(localized: "Custom Headers"))
            .font(.subheadline)
          Spacer()
        }
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
      }
      .adaptiveButtonStyle(.plain, hoverEffect: false)

      if showsCustomHeaders {
        VStack(alignment: .leading, spacing: 8) {
          CustomHeadersEditorView(headers: $customHeaders, showsTitle: false)
          Text(
            String(
              localized:
                "Sent only to this address, for example Cloudflare Access service token headers. Values are treated as secrets."
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(fieldBackgroundColor)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(.primary.opacity(0.05))
        )
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var revealedForm: some View {
    Group {
      FieldContainer(
        title: "Instance Name (Optional)",
        systemImage: "tag",
        containerBackground: fieldBackgroundColor
      ) {
        TextField(String(localized: "e.g. \"Home\" or \"Work\""), text: $instanceName)
          .autocorrectionDisabled()
          .focused($focusedField, equals: .instanceName)
          .onSubmit { advanceFocus(from: .instanceName) }
      }

      if probeState == .unclaimed {
        Text(
          String(
            localized:
              "This server has not been initialized yet. Create the first administrator account to get started."
          )
        )
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)

        FieldContainer(
          title: "Email",
          systemImage: "envelope",
          containerBackground: fieldBackgroundColor
        ) {
          TextField(String(localized: "Enter your email"), text: $usernameText)
            .textContentType(.emailAddress)
            #if os(iOS) || os(tvOS)
              .autocapitalization(.none)
              .keyboardType(.emailAddress)
            #endif
            .autocorrectionDisabled()
            .focused($focusedField, equals: .email)
            .onSubmit { advanceFocus(from: .email) }
            .onChange(of: usernameText) { _, _ in
              setLoginErrorMessage(nil)
            }
        }

        FieldContainer(
          title: "Password",
          systemImage: "lock",
          containerBackground: fieldBackgroundColor
        ) {
          SecureField(String(localized: "Enter your password"), text: $password)
            .textContentType(.newPassword)
            .focused($focusedField, equals: .password)
            .onSubmit { advanceFocus(from: .password) }
            .onChange(of: password) { _, _ in
              setLoginErrorMessage(nil)
            }
        }

        FieldContainer(
          title: "Confirm Password",
          systemImage: "lock",
          containerBackground: fieldBackgroundColor
        ) {
          SecureField(String(localized: "Confirm your password"), text: $confirmPassword)
            .textContentType(.newPassword)
            .focused($focusedField, equals: .confirmPassword)
            .onSubmit { advanceFocus(from: .confirmPassword) }
            .onChange(of: confirmPassword) { _, _ in
              setLoginErrorMessage(nil)
            }
        }

        if !confirmPassword.isEmpty && confirmPassword != password {
          errorHint(String(localized: "Passwords do not match"))
        }
      } else {
        // Auth method picker
        Picker(String(localized: "Authentication Method"), selection: $authMethod) {
          Text(String(localized: "Username & Password")).tag(AuthenticationMethod.basicAuth)
          Text(String(localized: "API Key")).tag(AuthenticationMethod.apiKey)
        }
        .pickerStyle(.segmented)
        .onChange(of: authMethod) { _, _ in
          setLoginErrorMessage(nil)
        }

        // Conditional fields based on auth method
        switch authMethod {
        case .basicAuth:
          FieldContainer(
            title: "Username",
            systemImage: "person",
            containerBackground: fieldBackgroundColor
          ) {
            TextField(String(localized: "Enter your username"), text: $usernameText)
              .textContentType(.username)
              #if os(iOS) || os(tvOS)
                .autocapitalization(.none)
              #endif
              .autocorrectionDisabled()
              .focused($focusedField, equals: .username)
              .onSubmit { advanceFocus(from: .username) }
              .onChange(of: usernameText) { _, _ in
                setLoginErrorMessage(nil)
              }
          }

          FieldContainer(
            title: "Password",
            systemImage: "lock",
            containerBackground: fieldBackgroundColor
          ) {
            SecureField(String(localized: "Enter your password"), text: $password)
              .textContentType(.password)
              .focused($focusedField, equals: .password)
              .onSubmit { advanceFocus(from: .password) }
              .onChange(of: password) { _, _ in
                setLoginErrorMessage(nil)
              }
          }

        case .apiKey:
          FieldContainer(
            title: "API Key",
            systemImage: "key",
            containerBackground: fieldBackgroundColor
          ) {
            SecureField(String(localized: "Enter your API Key"), text: $apiKey)
              .textContentType(.password)
              #if os(iOS) || os(tvOS)
                .autocapitalization(.none)
              #endif
              .autocorrectionDisabled()
              .focused($focusedField, equals: .apiKey)
              .onSubmit { advanceFocus(from: .apiKey) }
              .onChange(of: apiKey) { _, _ in
                setLoginErrorMessage(nil)
              }
          }
        }
      }

      if probeState == .unclaimed || authMethod == .basicAuth {
        Toggle(isOn: $autoCreateApiKey) {
          VStack(alignment: .leading, spacing: 2) {
            Text(String(localized: "Auto-create API Key"))
              .font(.callout)
            Text(
              String(
                localized:
                  "Replace password authentication with a generated API key that never expires."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }

      if let loginErrorMessage {
        errorHint(loginErrorMessage)
          .transition(.opacity.combined(with: .move(edge: .top)))
      }

      Button(action: login) {
        HStack(spacing: 8) {
          if authViewModel.isLoading {
            LoadingIcon()
          } else {
            if probeState == .unclaimed {
              Text(String(localized: "Create Account"))
            } else {
              Text(String(localized: "Login"))
            }
            Image(systemName: "arrow.right.circle.fill")
          }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
      }
      #if os(iOS) || os(macOS)
        .frame(maxWidth: 360)
      #endif
      .frame(maxWidth: .infinity, alignment: .center)
      .adaptiveButtonStyle(.borderedProminent)
      .disabled(!isFormValid || authViewModel.isLoading)
      .padding(.top, 8)
    }
  }

  private func errorHint(_ text: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.red)
      Text(text)
        .font(.footnote)
        .foregroundStyle(.red)
        .multilineTextAlignment(.leading)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.top, 4)
  }

  private func setLoginErrorMessage(_ message: String?) {
    guard loginErrorMessage != message else { return }
    withAnimation(.appCurve(0.2)) {
      loginErrorMessage = message
    }
  }

  private var fieldBackgroundColor: Color {
    #if os(macOS)
      Color(nsColor: .textBackgroundColor)
    #elseif os(iOS)
      Color(.secondarySystemBackground)
    #else
      Color.white.opacity(0.08)
    #endif
  }

  private func formattedErrorMessage(from error: Error) -> String {
    if let apiError = error as? APIError {
      return apiError.description
    }
    if let localizedError = error as? LocalizedError, let message = localizedError.errorDescription {
      return message
    }
    return error.localizedDescription
  }

  private func advanceFocus(from field: LoginField) {
    switch field {
    case .serverURL:
      if probeState == .failed {
        retryFailedProbe()
      } else {
        focusedField = .instanceName
      }
    case .instanceName:
      if probeState == .unclaimed {
        focusedField = .email
      } else {
        focusedField = authMethod == .apiKey ? .apiKey : .username
      }
    case .email, .username:
      focusedField = .password
    case .password:
      if probeState == .unclaimed {
        focusedField = .confirmPassword
      } else {
        submitIfValid()
      }
    case .confirmPassword, .apiKey:
      submitIfValid()
    }
  }

  private func submitIfValid() {
    guard isFormValid, !authViewModel.isLoading else { return }
    login()
  }
}

private struct FieldContainer<Content: View>: View {
  let title: LocalizedStringKey
  let systemImage: String
  let containerBackground: Color
  private let content: Content

  init(
    title: LocalizedStringKey,
    systemImage: String,
    containerBackground: Color,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.systemImage = systemImage
    self.containerBackground = containerBackground
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label(title, systemImage: systemImage)
        .font(.subheadline)
        .foregroundStyle(.secondary)

      content
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(containerBackground)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(.primary.opacity(0.05))
        )
    }
  }
}

private struct ProbeKey: Hashable {
  let url: String
  let headers: [CustomHTTPHeader]
  let attempt: Int
}

private enum ProbeState {
  case idle
  case probing
  case claimed
  case unclaimed
  case failed
}

private enum LoginField: Hashable {
  case serverURL
  case instanceName
  case email
  case username
  case password
  case confirmPassword
  case apiKey
}
