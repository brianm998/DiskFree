import SwiftUI

struct SettingsView: View {
    @Environment(ViewModel.self) var viewModel: ViewModel

    var generalSettings: some View {
        @Bindable var viewModel = viewModel

        return VStack(alignment: .leading) {
            Text("General")
              .font(.system(size: 18))
              .foregroundColor(.secondary)

            Picker("Chart Type", selection: $viewModel.preferences.chartType) {
                ForEach(ChartType.allCases) { type in
                    Text(type.description)
                }
            }
              .onChange(of: viewModel.preferences.chartType) { _, value in
                  viewModel.update()
              }

            Toggle(isOn: $viewModel.preferences.showUsedSpace) {
                Text("show used space")
            }
              .onChange(of: viewModel.preferences.showUsedSpace) { _, value in
                  viewModel.update()
              }

            Toggle(isOn: $viewModel.preferences.showFreeSpace) {
                Text("show free space")
            }
              .onChange(of: viewModel.preferences.showFreeSpace) { _, value in
                  viewModel.update()
              }

            
            HStack {
                Text("Check Every")
                TextField("\(viewModel.preferences.localPollIntervalSeconds)",
                          value: $viewModel.preferences.localPollIntervalSeconds,
                          format: .number)
                  .frame(maxWidth: 50)
                  .onChange(of: viewModel.preferences.localPollIntervalSeconds) { _, _ in
                      viewModel.sanitizePreferences()
                      viewModel.update()
                  }
                Text("Seconds")
            }

            HStack {
                Text("Keep")
                TextField("\(viewModel.preferences.maxDataAgeMinutes)",
                          value: $viewModel.preferences.maxDataAgeMinutes,
                          format: .number)
                  .onChange(of: viewModel.preferences.maxDataAgeMinutes) { _, value in
                      viewModel.sanitizePreferences()
                      viewModel.updateManager()
                      viewModel.update()
                  }

                  .frame(maxWidth: 50)
                Text("Minutes of Data")
            }
        }
    }    

    var networkVolumeSettings: some View {
        @Bindable var viewModel = viewModel
        return VStack(alignment: .leading) {
            Text("Network")
              .font(.system(size: 18))
              .foregroundColor(.secondary)
            
            Text("DiskFree can show any of these")
              .font(.system(size: 10))
              .foregroundColor(.secondary)


            ScrollView {
                VStack(alignment: .leading) {
                    // XXX sort by something else than this VVV later
                    ForEach($viewModel.networkVolumes) { volumeView in
                        NetworkVolumeChoiceItemView(volumeViewModel: volumeView)
                    }
                }
            }
        }
    }
    
    var localVolumeSettings: some View {
        @Bindable var viewModel = viewModel
        return VStack(alignment: .leading) {
            Text("Local")
              .font(.system(size: 18))
              .foregroundColor(.secondary)
            
            Text("DiskFree can show any of these")
              .font(.system(size: 10))
              .foregroundColor(.secondary)

            ScrollView {
                VStack(alignment: .leading) {
                    ForEach($viewModel.localVolumes) { volumeView in
                        LocalVolumeChoiceItemView(volumeViewModel: volumeView)
                    }
                }
            }
            HStack {
                Button(action: { viewModel.selectAll() }) {
                    Text("Select All")
                }
                Button(action: { viewModel.clearAll() }) {
                    Text("Clear All")
                }
            }
        }
    }
    
    var audioSettings: some View {
        @Bindable var viewModel = viewModel

        return VStack(alignment: .leading) {
            Text("Audio")
              .font(.system(size: 18))
              .foregroundColor(.secondary)

            Text("DiskFree can speak when space runs too low.")
              .font(.system(size: 10))
              .foregroundColor(.secondary)

            VStack(alignment: .leading) {
                Toggle(isOn: $viewModel.preferences.soundVoiceOnWarnings) {
                    Text("Say Warnings")
                }
                  .onChange(of: viewModel.preferences.soundVoiceOnWarnings) { _, _ in
                      viewModel.update()
                  }

                HStack {
                    Text("Below")
                    TextField("\(viewModel.preferences.lowSpaceWarningThresholdGigs)",
                              value: $viewModel.preferences.lowSpaceWarningThresholdGigs,
                              format: .number)
                      .disabled(!viewModel.preferences.soundVoiceOnWarnings)
                      .frame(maxWidth: 40)
                      .onChange(of: viewModel.preferences.lowSpaceWarningThresholdGigs) { _, _ in
                          viewModel.update()
                      }
                    
                    Text("Gigs")
                }
            VoiceChooserView(labelText: "Voice:",
                             voice: $viewModel.preferences.warningVoice)
              .frame(maxWidth: 180)
              .disabled(!viewModel.preferences.soundVoiceOnWarnings)
              .onChange(of: viewModel.preferences.warningVoice) { _, value in
                  viewModel.update()
              }
            }
              .padding()
              .background(.yellow.opacity(0.25))

            VStack(alignment: .leading) {
                Toggle(isOn: $viewModel.preferences.soundVoiceOnErrors) {
                    Text("Say Errors")
                }
                  .onChange(of: viewModel.preferences.soundVoiceOnErrors) { _, _ in
                      viewModel.update()
                  }
                HStack {
                    Text("Below")
                    TextField("\(viewModel.preferences.lowSpaceErrorThresholdGigs)",
                              value: $viewModel.preferences.lowSpaceErrorThresholdGigs,
                              format: .number)
                      .frame(maxWidth: 40)
                      .disabled(!viewModel.preferences.soundVoiceOnErrors)
                      .onChange(of: viewModel.preferences.lowSpaceErrorThresholdGigs) { _, _ in
                          viewModel.update()
                      }
                    Text("Gigs")
                }
            
            VoiceChooserView(labelText: "Voice:",
                             voice: $viewModel.preferences.errorVoice)
              .frame(maxWidth: 180)
              .disabled(!viewModel.preferences.soundVoiceOnErrors)
              .onChange(of: viewModel.preferences.errorVoice) { _, value in
                  viewModel.update()
              }
            }
              .padding()
              .background(.red.opacity(0.25))
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: { viewModel.preferences.showSettingsView = false } ) {
                Image(systemName: "xmark")
            }
              .buttonStyle(BorderlessButtonStyle())

            VStack(alignment: .center) {
                Text("Settings")
                  .font(.system(size: 28))
                  .foregroundColor(.secondary)
                Spacer()
                HStack(alignment: .top) {
                    generalSettings
                    localVolumeSettings
                    networkVolumeSettings
                    audioSettings
                }
                  .frame(minWidth: 600)
            }
        }
          .padding()
    }
}
