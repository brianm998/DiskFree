import SwiftUI
import Charts

// each row in the combind chart legend
struct CombinedChartLegendItemView: View {
    let volumeView: VolumeViewModel
    let legendFontSize: Double

    var volumeIcon: some View {
        if volumeView.isNetwork {
            Image(systemName: "server.rack")
              .resizable()
              .frame(width: legendFontSize*0.6,
                     height: legendFontSize*0.6)
              .opacity(0.6)
        } else if volumeView.isInternal {
            Image(systemName: "internaldrive")
              .resizable()
              .frame(width: legendFontSize*0.6,
                     height: legendFontSize*0.6)
              .opacity(0.6)
        } else {
            Image(systemName: "externaldrive")
              .resizable()
              .frame(width: legendFontSize*0.6,
                     height: legendFontSize*0.6)
              .opacity(0.6)
        }
    }
    
    // size helpers: independent of the rate so the legend grid columns never
    // resize (task 150)
    static func arrowSize(fontSize: Double) -> Double {
        fontSize * 0.65
    }

    static func rateFontSize(fontSize: Double) -> Double {
        fontSize / 2.5
    }

    // wide enough for four digits plus "MB/s" at the rate font size
    static func rateColumnWidth(fontSize: Double) -> Double {
        rateFontSize(fontSize: fontSize) * 5.0
    }

    /// shown, but invisible, when there is no rate: same width as the real text
    static let placeholderNumber = "0000"
    static let placeholderUnit = "MB/s"

    // the one calculation behind the number, the unit and the arrow
    var rate: VolumeViewModel.ChangeRate? {
        volumeView.changeRate
    }

    var changeColor: Color {
        rate?.direction == .down ? .red : .green
    }

    var showsChange: Bool {
        rate != nil
    }

    var changeArrow: some View {
        let size = Self.arrowSize(fontSize: legendFontSize)
        let isDown = rate?.direction == .down
        return Image(systemName: isDown ? "arrow.down" : "arrow.up")
          .resizable()
          .aspectRatio(contentMode: .fit)
          .foregroundColor(changeColor)
          .opacity(showsChange ? (isDown ? 0.7 : 1) : 0)
          .frame(width: size, height: size)
    }

    var volumeChange: some View {
        let fs = legendFontSize
        let font = Font.system(size: Self.rateFontSize(fontSize: fs)).monospacedDigit()
        // the placeholder keeps the column the same width when there is no rate
        let text = rate?.numberAndUnit
        return VStack(alignment: .leading) {
            Text(showsChange ? (text?.number ?? Self.placeholderNumber) : Self.placeholderNumber)
              .font(font)
            Text(showsChange ? (text?.unit ?? Self.placeholderUnit) : Self.placeholderUnit)
              .font(font)
        }
          .foregroundColor(changeColor)
          .opacity(showsChange ? 1 : 0)
          .frame(width: Self.rateColumnWidth(fontSize: fs), alignment: .leading)
    }

    var percentFullVisual: some View {
        // XXX make a cool little graph here
        GeometryReader { geometry in
            if let amountFull = volumeView.amountFull,
               let amountEmpty = volumeView.amountEmpty
            {
                VStack(spacing: 0) {
                    Rectangle()
                      .fill(.green)
                      .frame(height: geometry.size.height*amountEmpty)
//                      .border(.blue)
                    Rectangle()
                      .fill(.red)
                      .frame(height: geometry.size.height*amountFull)
//                      .border(.blue)
                }
                  .border(.gray)
            } else {
                Text("?")
                  .foregroundColor(.yellow)
            }
        }
    }
    
    var body: some View {
        GridRow(alignment: .lastTextBaseline) {

            // icon for local / network
            self.volumeIcon

            // text for where volume is mounted
            Text(volumeView.isMounted ? volumeView.volume.mountPath : "\(volumeView.volume.name) (not connected)")
              .font(.system(size: legendFontSize))
              .foregroundStyle(volumeView.isMounted ? volumeView.lineColor : Color.secondary)

            // text for free space available
            Text(volumeView.chartFreeLineText)
              .font(.system(size: legendFontSize))
              .foregroundStyle(volumeView.weightAdjustedColor)
              .lowSpacePulse(if: volumeView.showLowSpaceWarning)

            // battery like visual of amount left
            self.percentFullVisual
              .frame(width: legendFontSize/3,
                     height: legendFontSize)

            if let amountEmpty = volumeView.amountEmpty {
                // text for free space available
                Text(String(format: "%d%%", Int(amountEmpty*100)))
                  .font(.system(size: legendFontSize*0.8))
                       .foregroundStyle(volumeView.weightAdjustedColor)
            }
            
            
            // description of how much (if any) this volume has changed recently
            self.changeArrow
            self.volumeChange
        }
          .opacity(volumeView.isMounted ? 1 : 0.5)
          .help(volumeView.isMounted ? volumeView.helpText : "\(volumeView.volume.name) is not connected")
//        Spacer()

    }
}
