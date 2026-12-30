import SwiftUI

struct ChartViews: View {
    @Environment(ViewModel.self) var viewModel: ViewModel

    var body: some View {
        @Bindable var viewModel = viewModel

        return VStack(spacing: 4) {
            // the range picker drives both chart layouts and the toolbar text
            // (decision 4528); the choice is saved in preferences
            Picker("Range", selection: $viewModel.preferences.historyRange) {
                ForEach(HistoryRange.allCases) { range in
                    Text(range.label)
                }
            }
              .pickerStyle(.segmented)
              .frame(maxWidth: 320)
              .onChange(of: viewModel.preferences.historyRange) { _, _ in
                  viewModel.update()
              }

            switch viewModel.preferences.chartType {
            case .combined:
                CombinedChartView()
            case .separate:
                MultiChartView()
            }
        }
    }
}