pub mod attachments;
pub mod editor;
use crate::{
    amount,
    api::{Api, ApiError, Cmd, Reply},
    cache::Load,
    chat::*,
    ctx::{Clock, Ctx, ShellOp, ShellReply, Status, ask, shell},
    date::LocalDate,
    model::{Created, FoodLog, ItemRef, MealSlot, NewAdHocLog, NewLog, ProductId},
    nutrition::{self, Nutrient, Totals},
    nutrition_view::{NutrientView, fixed_display},
    text::{non_blank, unique_by},
};
use attachments::{Attachments, Barcode};
use editor::{Editor, Outcome};
use facet::Facet;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, VecDeque};

const CARD: &str = "chat-card";
const END: &str = "chat-end";

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
#[repr(C)]
pub enum RowId {
    Food(String),
    Log(String),
}

#[derive(Debug, Default)]
pub struct Model {
    messages: Vec<Message>,
    composer: Composer,
    request: Request,
    card: Vec<Row>,
    editor: Option<RowEditor>,
    attachments: Attachments,
    expanded: BTreeSet<RowId>,
    saving: SavingState,
    saved_names: Vec<String>,
    confirming_new: bool,
    clock: Option<Clock>,
    conversation: Option<String>,
    next_id: u32,
}

#[derive(Clone, Debug)]
struct Message {
    id: u32,
    content: MessageContent,
}

#[derive(Clone, Debug)]
enum MessageContent {
    User {
        text: String,
        photos: Vec<String>,
        barcode: Option<Barcode>,
    },
    Assistant {
        text: String,
        searches: Vec<String>,
    },
    SavedNote {
        names: Vec<String>,
    },
}

impl MessageContent {
    fn photos(&self) -> &[String] {
        match self {
            Self::User { photos, .. } => photos,
            Self::Assistant { .. } | Self::SavedNote { .. } => &[],
        }
    }
}

#[derive(Debug, Default)]
struct Composer {
    text: String,
    error: Option<ComposerError>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ComposerError {
    TooLong,
}

impl Composer {
    fn set(&mut self, text: String) {
        self.text = text;
        self.error = None;
    }

    fn clear(&mut self) {
        *self = Self::default();
    }

    fn mark_too_long(&mut self) {
        self.error = Some(ComposerError::TooLong);
    }

    fn error_key(&self) -> Option<&'static str> {
        match self.error {
            Some(ComposerError::TooLong) => Some("AssistantConversationMessageTooLong"),
            None => None,
        }
    }
}

#[derive(Debug)]
struct RowEditor {
    row: RowId,
    editor: Editor,
}

#[derive(Debug, Default)]
enum SavingState {
    #[default]
    Idle,
    Saving {
        ticket: u32,
        current: RowId,
        queue: VecDeque<RowId>,
    },
}

impl SavingState {
    fn is_saving(&self) -> bool {
        matches!(self, Self::Saving { .. })
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum MessageKind {
    User,
    Assistant { searches: Vec<String> },
    SavedNote,
}

#[derive(Clone, Debug, Default, PartialEq)]
enum Request {
    #[default]
    Idle,
    Sending {
        ticket: u32,
        message: u32,
    },
    Failed(ApiError),
}

#[derive(Clone, Debug)]
struct Row {
    item: Item,
    save: Save,
}

#[derive(Clone, Debug)]
enum Item {
    Food(CardFood),
    Log(CardLog),
}

#[derive(Clone, Debug, PartialEq)]
enum Save {
    Unsaved,
    Saving,
    Saved,
    Failed(Problem),
    /// The server may have it. Only the user can tell, so nothing retries this by itself.
    Uncertain(ApiError),
}

#[derive(Clone, Debug, PartialEq)]
enum Problem {
    FoodNotSaved,
    InvalidFood,
    FoodChanged,
    Rejected(ApiError),
}

impl Row {
    fn id(&self) -> RowId {
        match &self.item {
            Item::Food(food) => RowId::Food(food.id.to_string()),
            Item::Log(log) => RowId::Log(log.id.to_string()),
        }
    }

    fn name(&self) -> &str {
        match &self.item {
            Item::Food(food) => &food.draft.name,
            Item::Log(log) => &log.name,
        }
    }

    fn is_editable(&self) -> bool {
        !matches!(self.save, Save::Saving | Save::Saved)
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum ChatEvent {
    Composer(String),
    Send,
    Retry,
    Cancel,
    NewChat,
    ConfirmNewChat,
    CancelNewChat,
    Attachments(attachments::Event),
    ToggleRow(RowId),
    EditRow(RowId),
    RemoveRow(RowId),
    SaveRow(RowId),
    SaveAll,
    Editor(editor::Event),
    #[serde(skip)]
    #[facet(skip)]
    ClockRead(u32, ShellReply),
    #[serde(skip)]
    #[facet(skip)]
    Replied(u32, ShellReply),
    #[serde(skip)]
    #[facet(skip)]
    FoodSaved(u32, #[facet(opaque)] Reply<Created>),
    #[serde(skip)]
    #[facet(skip)]
    LogSaved(u32, #[facet(opaque)] Reply<FoodLog>),
}
pub type Event = ChatEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ChatView {
    pub status: Status,
    pub available: bool,
    pub messages: Vec<MessageView>,
    pub composer: String,
    pub composer_error: Option<String>,
    pub can_send: bool,
    pub sending: bool,
    pub saving: bool,
    pub can_change_card: bool,
    pub can_new_chat: bool,
    pub error: Option<String>,
    pub can_retry: bool,
    pub attachments: attachments::View,
    pub offers_photo: bool,
    pub supports_images: bool,
    pub card: Option<CardView>,
    pub editor: Option<editor::View>,
    pub confirming_new_chat: bool,
}
pub type View = ChatView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct MessageView {
    pub id: String,
    pub kind: MessageKind,
    pub text: String,
    pub photos: Vec<String>,
    pub barcode: Option<Barcode>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct CardView {
    pub groups: Vec<GroupView>,
    pub total_kcal: Option<String>,
    pub saved_count: String,
    pub saved_any: bool,
    pub can_save: bool,
    pub show_save: bool,
    pub save_label: String,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct GroupView {
    pub title: String,
    pub rows: Vec<RowView>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ChatRowView {
    pub id: RowId,
    pub name: String,
    pub brand: Option<String>,
    pub quantity: String,
    pub kcal: String,
    pub origin: Option<String>,
    pub origin_url: Option<String>,
    pub notes: Vec<String>,
    /// `notes` again, by kind, for the web's card.
    pub warnings: Vec<String>,
    pub assumptions: Vec<String>,
    pub changed_since_found: Option<String>,
    /// Whether it changes a food already saved.
    pub edits_saved_food: bool,
    pub changes: Vec<ChangeView>,
    pub details: Vec<ChangeView>,
    pub nutrients: Vec<NutrientView>,
    pub expanded: bool,
    /// Whether the row's contents may be edited.
    pub editable: bool,
    /// Whether editing or removing the row is possible right now.
    pub can_edit: bool,
    pub state: RowState,
}
pub type RowView = ChatRowView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ChangeView {
    pub label: String,
    pub before: Option<String>,
    pub after: Option<String>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum RowState {
    Unsaved,
    Saving,
    Saved,
    Failed {
        message: String,
        /// The server may have it after all.
        uncertain: bool,
    },
}

/// The server turned the message itself down, so sending it again can't help.
fn refuses_message(error: &ApiError) -> bool {
    error.status() == Some(413)
        || error.code().starts_with("photo")
        || matches!(
            error.code(),
            "too_many_photos" | "invalid_chat" | "unexpected_field"
        )
}

fn can_retry(error: &ApiError) -> bool {
    !error.is_unauthorized()
        && !matches!(error.code(), "chat_incomplete" | "assistant_disabled")
        && !refuses_message(error)
}

impl Model {
    pub fn sync(&mut self, ctx: &mut Ctx) {
        ctx.need_chat(());
        if self.editor.is_some() {
            ctx.need_nutrients(());
        }
    }

    pub fn leave(&mut self) -> bool {
        self.attachments.close_entry()
    }

    fn ticket(&mut self) -> u32 {
        self.next_id += 1;
        self.next_id
    }

    fn row(&self, id: &RowId) -> Option<&Row> {
        self.card.iter().find(|r| r.id() == *id)
    }

    fn row_mut(&mut self, id: &RowId) -> Option<&mut Row> {
        self.card.iter_mut().find(|r| r.id() == *id)
    }

    fn logs(&mut self) -> impl Iterator<Item = &mut CardLog> {
        self.card.iter_mut().filter_map(|r| {
            if let Item::Log(log) = &mut r.item {
                Some(log)
            } else {
                None
            }
        })
    }

    fn sent_photos(&self) -> Vec<String> {
        self.messages
            .iter()
            .flat_map(|m| m.content.photos().iter().cloned())
            .collect()
    }

    fn is_sending(&self) -> bool {
        matches!(self.request, Request::Sending { .. })
    }

    fn is_saving(&self) -> bool {
        self.saving.is_saving()
    }

    fn can_change_card(&self) -> bool {
        !self.is_sending() && !self.is_saving()
    }

    fn can_send(&self) -> bool {
        self.can_change_card()
            && self.editor.is_none()
            && !self.attachments.is_busy()
            && !(self.composer.text.trim().is_empty() && self.attachments.is_empty())
    }

    fn say(&mut self, content: MessageContent) -> u32 {
        let id = self.ticket();
        self.messages.push(Message { id, content });
        id
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::Composer(text) => self.composer.set(text),
            Event::Send if self.can_send() => {
                let text = self.composer.text.trim().to_owned();
                if text.chars().count() > MAX_MESSAGE {
                    self.composer.mark_too_long();
                    return Cmd::done();
                }
                self.composer.clear();
                let (photos, barcode) = self.attachments.take();
                let message = self.say(MessageContent::User {
                    text,
                    photos,
                    barcode,
                });
                return shell(ShellOp::ScrollTo(END.into())).and(self.ask_clock(message));
            }
            Event::Send => {}
            Event::Retry => {
                let retry = matches!(&self.request, Request::Failed(e) if can_retry(e))
                    && self.can_change_card();
                if let Some(index) = self
                    .messages
                    .iter()
                    .rposition(|m| matches!(m.content, MessageContent::User { .. }))
                    .filter(|_| retry)
                {
                    // The question must be the last turn, after any note about rows saved since.
                    let asked = self.messages.remove(index);
                    let id = asked.id;
                    self.messages.push(asked);
                    return self.ask_clock(id);
                }
            }
            Event::Cancel => {
                if let Request::Sending { message, .. } = self.request {
                    self.take_back(message);
                    return shell(ShellOp::CancelChat);
                }
            }
            Event::ClockRead(ticket, reply) => return self.send(ticket, reply, ctx),
            Event::Replied(ticket, reply) => return self.replied(ticket, reply, ctx),
            Event::NewChat if self.is_saving() => {}
            Event::NewChat if self.card.iter().any(|r| r.save != Save::Saved) => {
                self.confirming_new = true
            }
            Event::NewChat | Event::ConfirmNewChat => return self.start_over(),
            Event::CancelNewChat => self.confirming_new = false,
            Event::Attachments(event) => {
                let sent = self.sent_photos().len();
                return self
                    .attachments
                    .update(event, sent, ctx)
                    .map_event(Event::Attachments);
            }
            Event::ToggleRow(id) => {
                if !self.expanded.remove(&id) {
                    self.expanded.insert(id);
                }
            }
            Event::EditRow(id) => {
                let row = self
                    .row(&id)
                    .filter(|r| r.is_editable() && self.can_change_card());
                let editor = row.map(|r| match &r.item {
                    Item::Food(food) => Editor::food(food),
                    Item::Log(log) => Editor::log(log),
                });
                if let Some(editor) = editor {
                    self.editor = Some(RowEditor { row: id, editor });
                    return shell(ShellOp::ScrollTo(CARD.into()));
                }
            }
            Event::RemoveRow(id) => {
                if self.can_change_card() && self.row(&id).is_some_and(Row::is_editable) {
                    self.remove_row(&id);
                }
            }
            Event::Editor(event) => return self.edit(event, ctx),
            Event::SaveRow(id) => {
                let food = match self.row(&id).map(|r| &r.item) {
                    Some(Item::Log(CardLog {
                        item: CardItem::NewFood { food_id },
                        ..
                    })) => Some(RowId::Food(food_id.to_string())),
                    _ => None,
                };
                return self.start_saving(food.into_iter().chain([id]).collect(), ctx);
            }
            Event::SaveAll => {
                let savable = self
                    .card
                    .iter()
                    .filter(|r| matches!(r.save, Save::Unsaved | Save::Failed(_)))
                    .map(Row::id)
                    .collect();
                return self.start_saving(savable, ctx);
            }
            Event::FoodSaved(ticket, reply) => {
                let saved = reply.map(|created| {
                    ctx.store.food_changed(&created.id);
                    Some(created.id)
                });
                return self.row_saved(ticket, saved, ctx);
            }
            Event::LogSaved(ticket, reply) => {
                let native = ctx.is_native();
                let saved = reply.map(|log| {
                    ctx.store.log_saved(&log, native);
                    None
                });
                return self.row_saved(ticket, saved, ctx);
            }
        }
        Cmd::done()
    }

    fn ask_clock(&mut self, message: u32) -> Cmd<Event> {
        let ticket = self.ticket();
        self.request = Request::Sending { ticket, message };
        ask(ShellOp::ReadClock, move |reply| {
            Event::ClockRead(ticket, reply)
        })
    }

    fn is_current(&self, ticket: u32) -> bool {
        matches!(self.request, Request::Sending { ticket: current, .. } if current == ticket)
    }

    fn send(&mut self, ticket: u32, reply: ShellReply, ctx: &Ctx) -> Cmd<Event> {
        if !self.is_current(ticket) {
            return Cmd::done();
        }
        let ShellReply::Clock { clock, fresh_id } = reply else {
            self.request = Request::Failed(ApiError::Network);
            return Cmd::done();
        };
        let unsaved = |r: &&Row| r.save != Save::Saved;
        let mut card = Card::default();
        for row in self.card.iter().filter(unsaved) {
            match &row.item {
                Item::Food(food) => card.foods.push(food.clone()),
                Item::Log(log) => card.logs.push(log.clone()),
            }
        }
        let request = ChatRequest {
            conversation_id: self.conversation.get_or_insert(fresh_id).clone(),
            turns: self.turns(),
            today: clock.today.clone(),
            local_time: clock.local_time.clone(),
            country: known_country(clock.country.clone()),
            card: Some(card).filter(|c| *c != Card::default()),
        };
        self.clock = Some(clock);
        let request = serde_json::to_string(&request).expect("request bodies are plain data");
        let photos = self.sent_photos();
        ask(
            ShellOp::SendChat {
                url: ctx.api.chat_url(),
                request,
                photos,
            },
            move |reply| Event::Replied(ticket, reply),
        )
    }

    /// The newest turns, starting with something the user said, as the server requires.
    fn turns(&self) -> Vec<Turn> {
        let newest = &self.messages[self.messages.len().saturating_sub(MAX_TURNS)..];
        newest
            .iter()
            .skip_while(|m| matches!(m.content, MessageContent::Assistant { .. }))
            .map(|m| {
                let (role, text, photos, barcode) = match &m.content {
                    MessageContent::User {
                        text,
                        photos,
                        barcode,
                    } => (
                        TurnRole::User,
                        text.clone(),
                        photos.len(),
                        barcode.as_ref().map(|b| b.code.clone()),
                    ),
                    MessageContent::Assistant { text, .. } => {
                        (TurnRole::Assistant, text.clone(), 0, None)
                    }
                    MessageContent::SavedNote { names } => (
                        TurnRole::User,
                        format!("Saved: {}", names.join(", ")),
                        0,
                        None,
                    ),
                };
                Turn {
                    role,
                    text: text.chars().take(MAX_MESSAGE).collect(),
                    photos,
                    barcode,
                }
            })
            .collect()
    }

    /// Puts an unanswered message back in the composer.
    fn take_back(&mut self, message: u32) {
        self.request = Request::Idle;
        if let Some(index) = self.messages.iter().position(|m| m.id == message) {
            if let MessageContent::User {
                text,
                photos,
                barcode,
            } = self.messages.remove(index).content
            {
                let parts = [non_blank(&text), non_blank(&self.composer.text)];
                self.composer
                    .set(parts.into_iter().flatten().collect::<Vec<_>>().join("\n"));
                self.attachments.restore(photos, barcode);
            }
        }
    }

    fn replied(&mut self, ticket: u32, reply: ShellReply, ctx: &mut Ctx) -> Cmd<Event> {
        let Request::Sending {
            ticket: current,
            message,
        } = self.request
        else {
            return Cmd::done();
        };
        if current != ticket {
            return Cmd::done();
        }
        let reply = match reply {
            ShellReply::Http {
                status,
                retry_after,
                body,
            } => Api::chat_reply(status, retry_after, &body),
            ShellReply::TimedOut => Err(ApiError::Timeout),
            _ => Err(ApiError::Network),
        };
        match reply {
            Ok(reply) => {
                self.request = Request::Idle;
                if let Some(card) = reply.card {
                    self.replace_card(card);
                }
                let id = self.say(MessageContent::Assistant {
                    text: reply.message,
                    searches: reply.web_searches,
                });
                // A long card must not push the reply above it out of view.
                shell(ShellOp::ScrollTo(format!("chat-message-{id}")))
            }
            Err(error) => {
                ctx.failed(error.clone());
                if refuses_message(&error) {
                    self.take_back(message);
                }
                if error.code() == "assistant_disabled" {
                    ctx.store.chat.put(&(), ChatAvailability::Disabled);
                }
                self.request = Request::Failed(error);
                Cmd::done()
            }
        }
    }

    /// A row that may already be saved keeps saying so when the reply still carries it.
    fn replace_card(&mut self, card: Card) {
        let old = std::mem::take(&mut self.card);
        let items = card
            .foods
            .into_iter()
            .map(Item::Food)
            .chain(card.logs.into_iter().map(Item::Log));
        for item in items {
            let mut row = Row {
                item,
                save: Save::Unsaved,
            };
            let uncertain = old.iter().find(|r| {
                matches!(r.save, Save::Uncertain(_)) && r.id() == row.id() && r.name() == row.name()
            });
            if let Some(before) = uncertain {
                row.save = before.save.clone();
            }
            self.card.push(row);
        }
        let shown: BTreeSet<RowId> = self.card.iter().map(Row::id).collect();
        self.expanded.retain(|id| shown.contains(id));
        // Every row was replaced, so any open editor pointed at the old one.
        self.editor = None;
    }

    fn start_over(&mut self) -> Cmd<Event> {
        self.confirming_new = false;
        if self.is_saving() {
            return Cmd::done();
        }
        let mut photos = self.sent_photos();
        photos.extend(self.attachments.take().0);
        let cancel = if self.is_sending() {
            shell(ShellOp::CancelChat)
        } else {
            Cmd::done()
        };
        *self = Self {
            next_id: self.next_id,
            ..Self::default()
        };
        let forget = if photos.is_empty() {
            Cmd::done()
        } else {
            shell(ShellOp::ForgetPhotos(photos))
        };
        cancel.and(forget)
    }

    fn edit(&mut self, event: editor::Event, ctx: &Ctx) -> Cmd<Event> {
        let Some(active) = &mut self.editor else {
            return Cmd::done();
        };
        let id = active.row.clone();
        match active.editor.update(event, ctx) {
            Outcome::Open => return Cmd::done(),
            Outcome::Cancel => {}
            Outcome::Remove => self.remove_row(&id),
            Outcome::Food(food) => {
                self.logs().for_each(|log| log.follow(&food));
                if let Some(row) = self.row_mut(&id) {
                    *row = Row {
                        item: Item::Food(food),
                        save: Save::Unsaved,
                    };
                }
            }
            Outcome::Log(log) => {
                if let Some(row) = self.row_mut(&id) {
                    *row = Row {
                        item: Item::Log(log),
                        save: Save::Unsaved,
                    };
                }
            }
        }
        self.editor = None;
        shell(ShellOp::ScrollTo(CARD.into()))
    }

    fn remove_row(&mut self, id: &RowId) {
        if let Some(index) = self.card.iter().position(|r| r.id() == *id)
            && let Item::Food(food) = self.card.remove(index).item
        {
            self.logs().for_each(|log| log.revert(&food));
        }
        self.expanded.remove(id);
        if self.editor.as_ref().is_some_and(|active| active.row == *id) {
            self.editor = None;
        }
    }

    fn start_saving(&mut self, rows: Vec<RowId>, ctx: &Ctx) -> Cmd<Event> {
        if !self.can_change_card() || self.editor.is_some() {
            return Cmd::done();
        }
        self.save_next(rows.into(), ctx)
    }

    /// Saves one row at a time: a log of a new food needs that food's id first.
    fn save_next(&mut self, mut queue: VecDeque<RowId>, ctx: &Ctx) -> Cmd<Event> {
        self.saving = SavingState::Idle;
        while let Some(id) = queue.pop_front() {
            let Some(row) = self.row(&id).filter(|r| r.is_editable()) else {
                continue;
            };
            let item = row.item.clone();
            let ticket = self.ticket();
            let (save, request) = match self.save_request(ticket, &item, ctx) {
                Ok(request) => (Save::Saving, Some(request)),
                Err(problem) => (Save::Failed(problem), None),
            };
            self.row_mut(&id)
                .into_iter()
                .for_each(|r| r.save = save.clone());
            if let Some(request) = request {
                self.saving = SavingState::Saving {
                    ticket,
                    current: id,
                    queue,
                };
                return request;
            }
        }
        self.finish_saving();
        Cmd::done()
    }

    fn save_request(&self, ticket: u32, item: &Item, ctx: &Ctx) -> Result<Cmd<Event>, Problem> {
        let log = match item {
            Item::Food(food) => {
                let body = food.write().ok_or(Problem::InvalidFood)?;
                let done = move |r| Event::FoodSaved(ticket, r);
                return Ok(match &food.edits {
                    Some(edit) => ctx.api.update_food(edit.food_id.clone(), &body, done),
                    None => ctx.api.create_food(&body, done),
                });
            }
            Item::Log(log) => log,
        };
        let done = move |r| Event::LogSaved(ticket, r);
        let item = match &log.item {
            CardItem::Product { id } => ItemRef::Product(id.clone()),
            CardItem::Meal { id } => ItemRef::Meal(id.clone()),
            CardItem::NewFood { .. } => return Err(Problem::FoodNotSaved),
            CardItem::OneOff => {
                let body = NewAdHocLog {
                    log_date: log.log_date,
                    name: log.name.clone(),
                    brand: log.brand.clone(),
                    quantity: log.quantity.clone(),
                    nutrients: log.nutrients.clone(),
                    notes: None,
                    meal_slot: log.meal_slot,
                    device_timezone: ctx.timezone(),
                };
                return Ok(ctx.api.create_ad_hoc_log(&body, done));
            }
        };
        let body = NewLog {
            log_date: log.log_date,
            item,
            quantity: log.quantity.clone(),
            notes: None,
            meal_slot: log.meal_slot,
            device_timezone: ctx.timezone(),
        };
        Ok(ctx.api.create_log(&body, done))
    }

    fn row_saved(
        &mut self,
        ticket: u32,
        reply: Reply<Option<ProductId>>,
        ctx: &mut Ctx,
    ) -> Cmd<Event> {
        let (id, mut queue) = match &mut self.saving {
            SavingState::Saving {
                ticket: current,
                current: id,
                queue,
            } if *current == ticket => (id.clone(), std::mem::take(queue)),
            _ => return Cmd::done(),
        };
        self.saving = SavingState::Idle;
        let save = match reply {
            Ok(product_id) => {
                self.saved_names
                    .extend(self.row(&id).map(|r| r.name().to_owned()));
                if let (Some(product_id), RowId::Food(food_id)) = (product_id, &id) {
                    let food_id = CardFoodId::from(food_id.clone());
                    self.logs()
                        .for_each(|log| log.food_saved(&food_id, &product_id));
                }
                Save::Saved
            }
            Err(error) => {
                ctx.failed(error.clone());
                if error.is_unauthorized() {
                    queue.clear();
                }
                match error {
                    e if e.may_have_saved() => Save::Uncertain(e),
                    e if e.status() == Some(409) => Save::Failed(Problem::FoodChanged),
                    e => Save::Failed(Problem::Rejected(e)),
                }
            }
        };
        self.row_mut(&id)
            .into_iter()
            .for_each(|r| r.save = save.clone());
        self.save_next(queue, ctx)
    }

    fn finish_saving(&mut self) {
        self.saving = SavingState::Idle;
        let names = unique_by(std::mem::take(&mut self.saved_names), Clone::clone);
        if !names.is_empty() {
            self.say(MessageContent::SavedNote { names });
        }
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let load = ctx.store.chat.load(&());
        let (available, images) = match &load {
            Load::Ready(ChatAvailability::Enabled { supports_images }) => (true, *supports_images),
            _ => (false, false),
        };
        let sent = self.sent_photos().len();
        let saving = self.is_saving();
        let can_change_card = self.can_change_card();
        View {
            status: ctx.status(&load),
            available,
            messages: self
                .messages
                .iter()
                .map(|m| {
                    let (kind, text, photos, barcode) = match &m.content {
                        MessageContent::User {
                            text,
                            photos,
                            barcode,
                        } => (
                            MessageKind::User,
                            text.clone(),
                            photos.clone(),
                            barcode.clone(),
                        ),
                        MessageContent::Assistant { text, searches } => (
                            MessageKind::Assistant {
                                searches: searches.clone(),
                            },
                            text.clone(),
                            Vec::new(),
                            None,
                        ),
                        MessageContent::SavedNote { names } => (
                            MessageKind::SavedNote,
                            ctx.tf("ChatSavedNote", &[&names.join(", ")]),
                            Vec::new(),
                            None,
                        ),
                    };
                    MessageView {
                        id: format!("chat-message-{}", m.id),
                        kind,
                        text,
                        photos,
                        barcode,
                    }
                })
                .collect(),
            composer: self.composer.text.clone(),
            composer_error: self.composer.error_key().map(|key| ctx.t(key)),
            can_send: available && self.can_send(),
            sending: self.is_sending(),
            saving,
            can_change_card,
            can_new_chat: !saving,
            error: if let Request::Failed(e) = &self.request {
                Some(request_error(ctx, e))
            } else {
                None
            },
            can_retry: matches!(&self.request, Request::Failed(e) if can_retry(e)),
            attachments: self.attachments.view(ctx, images && can_change_card, sent),
            supports_images: images,
            offers_photo: images && self.offers_photo(sent),
            card: (!self.card.is_empty()).then(|| self.card_view(ctx)),
            editor: self.editor.as_ref().map(|active| active.editor.view(ctx)),
            confirming_new_chat: self.confirming_new,
        }
    }

    /// A barcode the assistant couldn't place: a photo of the label is the next thing to try.
    fn offers_photo(&self, sent: usize) -> bool {
        let answered = match self.messages.as_slice() {
            [.., question, reply] => {
                matches!(reply.content, MessageContent::Assistant { .. })
                    && matches!(
                        &question.content,
                        MessageContent::User {
                            photos,
                            barcode: Some(_),
                            ..
                        } if photos.is_empty()
                    )
            }
            _ => false,
        };
        answered
            && self.card.is_empty()
            && self.request == Request::Idle
            && self.attachments.photos.is_empty()
            && self.attachments.can_add_photos(sent)
    }

    fn card_view(&self, ctx: &Ctx) -> CardView {
        let mut groups: Vec<GroupView> = Vec::new();
        let foods = |wanted: &str| {
            let title = |food: &CardFood| match food.origin() {
                _ if food.edits.is_some() => "ChatEditedFood",
                Origin::Copy => "ChatCopiedFood",
                _ => "ChatNewFood",
            };
            self.card
                .iter()
                .filter(|r| matches!(&r.item, Item::Food(f) if title(f) == wanted))
                .map(|r| self.row_view(ctx, r))
                .collect::<Vec<_>>()
        };
        for title in ["ChatEditedFood", "ChatCopiedFood", "ChatNewFood"] {
            groups.push(GroupView {
                title: ctx.t(title),
                rows: foods(title),
            });
        }
        let logs: Vec<(&Row, &CardLog)> = self
            .card
            .iter()
            .filter_map(|r| {
                if let Item::Log(l) = &r.item {
                    Some((r, l))
                } else {
                    None
                }
            })
            .collect();
        for (_, first) in unique_by(logs.iter(), |(_, l)| (l.log_date, l.meal_slot)) {
            let same = logs
                .iter()
                .filter(|(_, l)| (l.log_date, l.meal_slot) == (first.log_date, first.meal_slot));
            groups.push(GroupView {
                title: self.group_title(ctx, first.log_date, first.meal_slot),
                rows: same.map(|(r, _)| self.row_view(ctx, r)).collect(),
            });
        }
        groups.retain(|g| !g.rows.is_empty());
        let saved = self.card.iter().filter(|r| r.save == Save::Saved).count();
        let has_savable = self
            .card
            .iter()
            .any(|r| matches!(r.save, Save::Unsaved | Save::Failed(_)));
        let total = Totals::of(logs.iter().map(|(_, l)| l.nutrients.as_slice()));
        CardView {
            groups,
            total_kcal: (logs.len() > usize::from(ctx.is_native())).then(|| kcal(ctx, &total)),
            saved_count: ctx.tf(
                "ChatSavedCount",
                &[&saved.to_string(), &self.card.len().to_string()],
            ),
            saved_any: saved > 0,
            can_save: self.can_change_card() && self.editor.is_none() && has_savable,
            show_save: has_savable || self.is_saving(),
            save_label: ctx.t(if saved > 0 {
                "ChatSaveRest"
            } else {
                "ChatSaveAll"
            }),
        }
    }

    fn group_title(&self, ctx: &Ctx, date: LocalDate, slot: Option<MealSlot>) -> String {
        let today = self
            .clock
            .as_ref()
            .is_some_and(|c| c.today == date.to_string());
        let day = if today {
            ctx.t("DiaryToday")
        } else {
            date.display(ctx.lang)
        };
        slot.map_or_else(|| day.clone(), |s| format!("{} · {day}", s.label(ctx.lang)))
    }

    fn row_view(&self, ctx: &Ctx, row: &Row) -> RowView {
        let id = row.id();
        let state = match &row.save {
            Save::Unsaved => RowState::Unsaved,
            Save::Saving => RowState::Saving,
            Save::Saved => RowState::Saved,
            Save::Failed(problem) => RowState::Failed {
                message: ctx.tf("ChatNotSaved", &[&problem_text(ctx, problem)]),
                uncertain: false,
            },
            Save::Uncertain(error) => RowState::Failed {
                message: ctx.tf("ChatMaybeSaved", &[&error.text(ctx.lang)]),
                uncertain: true,
            },
        };
        let editable = row.is_editable();
        let can_edit = editable && self.can_change_card();
        let shown = |nutrients: &[Nutrient]| {
            let mut sorted: Vec<&Nutrient> = nutrients.iter().collect();
            sorted.sort_by_key(|n| nutrition::rank(&n.code));
            sorted
                .into_iter()
                .map(|n| NutrientView {
                    code: n.code.clone(),
                    label: nutrition::label(ctx.lang, &n.code),
                    amount: format!("{} {}", amount::trimmed(n.amount, 2), n.unit),
                    value: n.amount.to_string(),
                    display_value: fixed_display(n.amount),
                    unit: n.unit.clone(),
                })
                .collect::<Vec<_>>()
        };
        let base = RowView {
            expanded: self.expanded.contains(&id),
            id,
            name: row.name().to_owned(),
            brand: None,
            quantity: String::new(),
            kcal: String::new(),
            origin: None,
            origin_url: None,
            notes: Vec::new(),
            warnings: Vec::new(),
            assumptions: Vec::new(),
            changed_since_found: None,
            edits_saved_food: false,
            changes: Vec::new(),
            details: Vec::new(),
            nutrients: Vec::new(),
            editable,
            can_edit,
            state,
        };
        match &row.item {
            Item::Log(log) => RowView {
                brand: log.brand.clone(),
                quantity: log.quantity.display(),
                kcal: kcal(ctx, &Totals::of([log.nutrients.as_slice()])),
                origin: match &log.item {
                    CardItem::Product { .. } | CardItem::Meal { .. } => None,
                    CardItem::OneOff => Some(ctx.t("ChatEstimate")),
                    CardItem::NewFood { food_id } => {
                        let edited = self.card.iter().any(|r| {
                            matches!(&r.item, Item::Food(f) if &f.id == food_id && f.edits.is_some())
                        });
                        Some(ctx.t(if edited {
                            "ChatEditedFood"
                        } else {
                            "ChatNewFood"
                        }))
                    }
                },
                notes: log.assumptions.clone(),
                assumptions: log.assumptions.clone(),
                nutrients: shown(&log.nutrients),
                ..base
            },
            Item::Food(food) => {
                let nutrients: Vec<Nutrient> = food
                    .draft
                    .nutrients
                    .iter()
                    .map(|n| Nutrient {
                        code: n.code.clone(),
                        amount: n.amount_per_100g,
                        unit: unit_of(&n.code),
                    })
                    .collect();
                let origin = food.origin();
                let warnings: Vec<String> = food
                    .warnings()
                    .iter()
                    .map(|warning| ctx.t(warning.key()))
                    .collect();
                let mut changed_since_found = None;
                if !food.changed_codes.is_empty() && matches!(origin, Origin::Online { .. }) {
                    let codes: Vec<String> = food
                        .changed_codes
                        .iter()
                        .map(|c| nutrition::label(ctx.lang, c))
                        .collect();
                    changed_since_found =
                        Some(ctx.tf("ChatChangedSinceFound", &[&codes.join(", ")]));
                }
                let notes = warnings
                    .iter()
                    .chain(&food.assumptions)
                    .chain(&changed_since_found)
                    .cloned()
                    .collect();
                RowView {
                    brand: food.draft.brand.clone(),
                    quantity: ctx.t("ChatPer100g"),
                    kcal: kcal(ctx, &Totals::of([nutrients.as_slice()])),
                    origin: Some(origin_text(ctx, &origin)),
                    origin_url: if let Origin::Online { url, .. } = origin {
                        Some(url)
                    } else {
                        None
                    },
                    notes,
                    warnings,
                    assumptions: food.assumptions.clone(),
                    changed_since_found,
                    edits_saved_food: food.edits.is_some(),
                    changes: food
                        .changes()
                        .into_iter()
                        .map(|c| change_view(ctx, c))
                        .collect(),
                    details: details(ctx, &food.draft),
                    nutrients: shown(&nutrients),
                    ..base
                }
            }
        }
    }
}

fn kcal(ctx: &Ctx, totals: &Totals) -> String {
    ctx.tf("DiaryKcal", &[&amount::trimmed(totals.kcal, 0)])
}

fn change_view(ctx: &Ctx, change: Change) -> ChangeView {
    let label = match change.label {
        ChangeLabel::Key(key) => ctx.t(key),
        ChangeLabel::Nutrient(code) => nutrition::label(ctx.lang, &code),
        ChangeLabel::Serving(unit) => format!("1 {unit}"),
    };
    ChangeView {
        label,
        before: change.before,
        after: change.after,
    }
}

fn details(ctx: &Ctx, draft: &Draft) -> Vec<ChangeView> {
    let row = |label: String, value: Option<String>| {
        value.map(|v| ChangeView {
            label,
            before: None,
            after: Some(v),
        })
    };
    let servings = draft.servings.iter().map(|s| {
        row(
            format!("1 {}", s.unit),
            Some(format!("{} g", amount::trimmed(s.grams_per_unit, 2))),
        )
    });
    [row(ctx.t("FoodEditorDefaultPortion"), draft.portion())]
        .into_iter()
        .chain(servings)
        .chain([
            row(
                ctx.t("FoodEditorCategories"),
                non_blank(&draft.categories.join(", ")),
            ),
            row(ctx.t("ChatBarcode"), draft.barcode.clone()),
        ])
        .flatten()
        .collect()
}

fn problem_text(ctx: &Ctx, problem: &Problem) -> String {
    match problem {
        Problem::FoodNotSaved => ctx.t("ChatSaveFoodFirst"),
        Problem::InvalidFood => ctx.t("ChatErrorInvalidFood"),
        Problem::FoodChanged => ctx.t("ChatFoodChanged"),
        Problem::Rejected(error) => error.text(ctx.lang),
    }
}

fn origin_text(ctx: &Ctx, origin: &Origin) -> String {
    ctx.t(match origin {
        Origin::Online { host, .. } => return ctx.tf("ChatFoundOnline", &[host]),
        Origin::User => "ChatFromYourMessage",
        Origin::Photo => "ChatFromPhoto",
        Origin::Library => "ChatFromLibrary",
        Origin::Copy => "ChatCopiedIntoLibrary",
        Origin::Estimate => "ChatEstimate",
    })
}

fn request_error(ctx: &Ctx, error: &ApiError) -> String {
    let key = match error {
        ApiError::Timeout => "AssistantTimeout",
        ApiError::Network => "AssistantNetworkError",
        ApiError::RateLimited(Some(s)) => {
            return ctx.tf("AssistantRateLimitedRetry", &[&s.to_string()]);
        }
        ApiError::RateLimited(None) => "AssistantBusy",
        _ => match error.code() {
            "chat_incomplete" => "ChatIncomplete",
            "chat_timed_out" => "AssistantTimeout",
            _ => return error.text(ctx.lang),
        },
    };
    ctx.t(key)
}
