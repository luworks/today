#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlatform

  /// "1 reminder", "5 reminders".
  func reminderCountText(_ n: Int) -> String { n == 1 ? "1 reminder" : "\(n) reminders" }

  /// What a list delete is about to do, so the alert can say how many reminders go with it.
  struct PendingListDeletion {
    let list: OneList
    let name: String
    let count: Int
    /// Today alone holds the list and its reminders, so Activity can put them back.
    var undoable = false
    var afterDelete: (() -> Void)?

    @MainActor
    static func make(_ list: OneList, context: ModelContext, afterDelete: (() -> Void)? = nil)
      -> PendingListDeletion
    {
      PendingListDeletion(
        list: list, name: ListName.display(list.name),
        count: ListActions.taskCount(in: list.name, context: context),
        undoable: ListActions.deleteIsUndoable(list, keepingTasks: false, context: context),
        afterDelete: afterDelete)
    }

    var message: String {
      count == 0
        ? "This list is empty."
        : "It has \(reminderCountText(count)). Keep them in your default list, or delete them with the list. "
          + (undoable
            ? "Deleting them can be undone in Activity." : "Deleting can't be undone.")
    }
  }

  extension View {
    /// Confirmation before deleting a list and the reminders in it.
    func deleteListAlert(
      _ pending: Binding<PendingListDeletion?>, reminders: any ReminderService, ledger: Ledger
    ) -> some View {
      modifier(DeleteListAlert(reminders: reminders, ledger: ledger, pending: pending))
    }
  }

  private struct DeleteListAlert: ViewModifier {
    let reminders: any ReminderService
    let ledger: Ledger
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.modelContext) private var context
    @Binding var pending: PendingListDeletion?

    /// Screens showing the list pop first and the delete runs once they are gone, so no visible row
    /// reads a model that was just deleted.
    private func run(_ item: PendingListDeletion, keepingTasks: Bool) {
      guard let after = item.afterDelete else {
        ListActions.delete(
          item.list, keepingTasks: keepingTasks, in: context, reminders: reminders, ledger: ledger,
          runtime: presentation.runtime)
        return
      }
      after()
      let context = context
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(500))
        ListActions.delete(
          item.list, keepingTasks: keepingTasks, in: context, reminders: reminders, ledger: ledger,
          runtime: presentation.runtime)
      }
    }

    func body(content: Content) -> some View {
      content.alert(
        Text(pending.map { "Delete “\($0.name)”?" } ?? "Delete List?"),
        isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
        presenting: pending
      ) { item in
        if item.count == 0 {
          Button("Delete", role: .destructive) {
            run(item, keepingTasks: false)
          }
        } else {
          Button("Delete List, Keep Reminders") {
            run(item, keepingTasks: true)
          }
          Button("Delete List and Reminders", role: .destructive) {
            run(item, keepingTasks: false)
          }
        }
        Button("Cancel", role: .cancel) {}
      } message: { item in
        Text(item.message)
      }
    }
  }

  /// New List / Name & Appearance: a big preview circle, the name, 12 colors and a grid of symbols.
  /// Creates a list when `list` is nil, otherwise edits it.
  package struct ListEditor: View {
    private let ledger: Ledger
    private let reminders: any ReminderService
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(sort: \OneList.order) private var lists: [OneList]

    let list: OneList?
    /// Called with the list that was just created.
    var onCreated: (@MainActor (OneList) -> Void)?

    @State private var name: String
    @State private var colorIndex: Int
    @State private var symbol: String
    @State private var pendingDelete: PendingListDeletion?
    @FocusState private var nameFocused: Bool

    package init(
      list: OneList? = nil, ledger: Ledger, reminders: any ReminderService,
      onCreated: (@MainActor (OneList) -> Void)? = nil
    ) {
      self.ledger = ledger
      self.reminders = reminders
      self.list = list
      self.onCreated = onCreated
      // Copied once: the sheet must not read the model again, it may be deleted while the sheet closes.
      _name = State(initialValue: list?.name ?? "")
      _colorIndex = State(initialValue: list?.colorIndex ?? 6)
      _symbol = State(initialValue: list?.symbol ?? "list.bullet")
    }

    private var color: Color { ReminderPalette.color(colorIndex) }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var problem: String? { ListActions.nameProblem(name, existing: lists, excluding: list) }

    package var body: some View {
      let trimmedName = trimmed
      let nameProblem = problem
      let canSaveNow = nameProblem == nil
      NavigationStack {
        ScrollView {
          VStack(spacing: 20) {
            ListGlyph(color: color, symbol: symbol, size: 92)
              .shadow(color: color.opacity(0.35), radius: 12, y: 6)
              .padding(.top, 8)

            VStack(spacing: 6) {
              TextField("List Name", text: $name)
                .focused($nameFocused)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .submitLabel(.done)
                .onSubmit { nameFocused = false }
                .padding(.vertical, 14)
                .padding(.horizontal, 36)
                .background(
                  Color(.secondarySystemGroupedBackground),
                  in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(alignment: .trailing) {
                  if !name.isEmpty {
                    Button {
                      name = ""
                    } label: {
                      Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .padding(.trailing, 12)
                    .accessibilityLabel("Clear name")
                  }
                }
              if !trimmedName.isEmpty, let nameProblem {
                Text(nameProblem)
                  .font(.footnote)
                  .foregroundStyle(.red)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .padding(.horizontal, 4)
                  .accessibilityIdentifier("listNameProblem")
              }
            }

            ListColorGrid(selectedIndex: colorIndex) { colorIndex = $0 }.equatable()

            ListSymbolGrid(selectedSymbol: symbol) { symbol = $0 }.equatable()

            if let list {
              Button(role: .destructive) {
                pendingDelete = .make(list, context: context) { dismiss() }
              } label: {
                Text("Delete List")
                  .frame(maxWidth: .infinity, minHeight: 44)
                  .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
              }
            }
          }
          .padding(.horizontal, 16)
          .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(.systemGroupedBackground))
        .performanceDestination("list.editor")
        .navigationTitle(list == nil ? "New List" : "Name & Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            Button("Done", action: save).fontWeight(.semibold).disabled(!canSaveNow)
          }
        }
        .onAppear { if list == nil { nameFocused = true } }
        .deleteListAlert($pendingDelete, reminders: reminders, ledger: ledger)
      }
      .tint(color)
      .presentationDetents([.large])
    }

    private func save() {
      if let list {
        guard ListActions.rename(list, to: name, in: context, ledger: ledger) else { return }
        ListActions.restyle(
          list, colorIndex: colorIndex, symbol: symbol, in: context, ledger: ledger)
      } else if let created = ListActions.create(
        name: name, colorIndex: colorIndex, symbol: symbol, in: context, ledger: ledger,
        runtime: presentation.runtime)
      {
        onCreated?(created)
      } else {
        return
      }
      dismiss()
    }
  }

  private struct ListColorGrid: View, Equatable {
    let selectedIndex: Int
    let onSelect: (Int) -> Void

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 6)
    private static let colorNames = [
      "Red", "Orange", "Yellow", "Green", "Mint", "Sky blue", "Blue", "Indigo", "Purple", "Pink",
      "Brown", "Gray",
    ]

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.selectedIndex == rhs.selectedIndex
    }

    var body: some View {
      LazyVGrid(columns: Self.columns, spacing: 14) {
        ForEach(ReminderPalette.colors.indices, id: \.self) { i in
          Button {
            onSelect(i)
          } label: {
            Circle()
              .fill(ReminderPalette.colors[i])
              .frame(width: 40, height: 40)
              .overlay {
                if i == selectedIndex {
                  Circle().strokeBorder(Color(.systemGray3), lineWidth: 3).padding(-5)
                }
              }
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(i < Self.colorNames.count ? Self.colorNames[i] : "Color \(i + 1)")
          .accessibilityAddTraits(i == selectedIndex ? .isSelected : [])
        }
      }
      .padding(16)
      .background(
        Color(.secondarySystemGroupedBackground),
        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
  }

  private struct ListSymbolGrid: View, Equatable {
    let selectedSymbol: String
    let onSelect: (String) -> Void

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)
    private static let symbolLabels: [String: String] = Dictionary(
      uniqueKeysWithValues: ReminderPalette.symbols.map { symbol in
        (
          symbol,
          symbol.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(
            of: ".", with: " ")
        )
      })

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.selectedSymbol == rhs.selectedSymbol
    }

    var body: some View {
      LazyVGrid(columns: Self.columns, spacing: 10) {
        ForEach(ReminderPalette.symbols, id: \.self) { s in
          Button {
            onSelect(s)
          } label: {
            Circle()
              .fill(Color(.systemGray5))
              .frame(width: 38, height: 38)
              .overlay {
                Image(systemName: s)
                  .font(.system(size: 17, weight: .medium))
                  .foregroundStyle(Color(.label).opacity(0.75))
              }
              .overlay {
                if s == selectedSymbol {
                  Circle().strokeBorder(Color(.systemGray3), lineWidth: 3).padding(-4)
                }
              }
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(Self.symbolLabels[s] ?? s)
          .accessibilityAddTraits(s == selectedSymbol ? .isSelected : [])
        }
      }
      .padding(16)
      .background(
        Color(.secondarySystemGroupedBackground),
        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
  }

#endif
