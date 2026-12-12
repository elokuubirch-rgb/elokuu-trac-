import SwiftUI
import UIKit

struct TrackStyleSheet: View {
    @Binding var style: TrackStyle
    @State private var book = TrackStyleRecipeBook.load()
    @State private var naming = false
    @State private var recipeName = ""
    private let haptic = UISelectionFeedbackGenerator()
    private let padSide: CGFloat = 148
    private let padSteps = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("颜色")
                Spacer()
                Text("大小/不透明度")
                Spacer()
                Text(LocalizedStringKey(style.preset.name))
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                pad
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(TrackColorPreset.all, id: \.id) { preset in
                            colorCard(preset)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .frame(height: padSide)
            HStack {
                Text("渲染模式").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                Picker("渲染模式", selection: modeBinding) {
                    ForEach(TrackRenderMode.allCases, id: \.self) { mode in
                        Text(LocalizedStringKey(mode.title)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }
            recipeSection
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(300), .height(560)])
        .presentationDragIndicator(.visible)
        .presentationBackground(.ultraThinMaterial)
        .presentationCornerRadius(24)
        .presentationBackgroundInteraction(.enabled)
    }

    private var recipeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("配方").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if book.isFull {
                    Text("最多保存 20 个配方").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("保存为配方") {
                        recipeName = ""
                        naming = true
                    }
                    .font(.footnote.weight(.semibold))
                }
            }
            if book.recipes.isEmpty {
                Text("还没有配方").font(.footnote).foregroundStyle(.secondary).padding(.top, 8)
            } else {
                List {
                    ForEach(book.recipes) { recipe in
                        recipeRow(recipe)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                            .swipeActions {
                                Button(role: .destructive) {
                                    book.remove(id: recipe.id)
                                    book.save()
                                } label: { Label("删除", systemImage: "trash") }
                            }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .alert("保存为配方", isPresented: $naming) {
            TextField("配方名称", text: $recipeName)
            Button("保存") {
                if book.add(name: recipeName, style: style) { book.save() }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func recipeRow(_ recipe: TrackStyleRecipe) -> some View {
        let colors = recipe.style.preset.historyStops.map { Color(uiColor: $0.uiColor) }
        return Button {
            haptic.selectionChanged()
            var next = recipe.style
            next.hiddenModes = style.hiddenModes
            style = next
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(LinearGradient(colors: colors.count > 1 ? colors : [colors[0], colors[0]],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 18, height: 18)
                Text(verbatim: recipe.name).font(.subheadline.weight(.medium))
                Spacer()
                Text(LocalizedStringKey(recipe.style.mode.title)).font(.caption).foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var modeBinding: Binding<TrackRenderMode> {
        Binding(get: { style.mode }, set: { value in
            guard value != style.mode else { return }
            haptic.selectionChanged()
            style.mode = value
        })
    }

    private func colorCard(_ preset: TrackColorPreset) -> some View {
        let selected = preset.id == style.presetID
        let colors = preset.historyStops.map { Color(uiColor: $0.uiColor) }
        return Button {
            guard !selected else { return }
            haptic.selectionChanged()
            style.presetID = preset.id
        } label: {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(colors: colors.count > 1 ? colors : [colors[0], colors[0]],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: selected ? 56 : 36)
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(.white.opacity(selected ? 0.9 : 0.18), lineWidth: selected ? 2 : 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(preset.name)))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var pad: some View {
        let steps = CGFloat(padSteps)
        let color = Color(uiColor: style.preset.lineColor.uiColor)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.white.opacity(0.08))
            ForEach(0...padSteps, id: \.self) { row in
                ForEach(0...padSteps, id: \.self) { column in
                    let x = CGFloat(column) / steps
                    let y = 1 - CGFloat(row) / steps
                    Circle()
                        .fill(color.opacity(0.15 + 0.85 * y))
                        .frame(width: 2 + 6 * x, height: 2 + 6 * x)
                        .position(x: 14 + x * (padSide - 28), y: 14 + CGFloat(row) / steps * (padSide - 28))
                }
            }
            Circle()
                .fill(color)
                .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                .frame(width: 16, height: 16)
                .position(x: 14 + CGFloat(style.size) * (padSide - 28),
                          y: 14 + CGFloat(1 - style.opacity) * (padSide - 28))
        }
        .frame(width: padSide, height: padSide)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            let size = snapped((value.location.x - 14) / (padSide - 28))
            let opacity = snapped(1 - (value.location.y - 14) / (padSide - 28))
            guard size != style.size || opacity != style.opacity else { return }
            haptic.selectionChanged()
            style.setSize(size)
            style.setOpacity(opacity)
        })
        .accessibilityElement()
        .accessibilityLabel(Text("大小/不透明度"))
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? 1.0 / Double(padSteps) : -1.0 / Double(padSteps)
            style.setSize(style.size + delta)
        }
    }

    private func snapped(_ value: CGFloat) -> Double {
        let clamped = min(1, max(0, Double(value)))
        return (clamped * Double(padSteps)).rounded() / Double(padSteps)
    }
}
