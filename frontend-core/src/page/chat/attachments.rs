use crate::{
    api::{Cmd, Reply},
    ctx::{Ctx, ShellOp, ShellReply, ask, shell},
    model::BarcodeLookup,
    scanner::{Scanner, ScannerEvent, digits, is_barcode},
};
use facet::Facet;
use serde::{Deserialize, Serialize};

const PER_MESSAGE: usize = 4;
const PER_CHAT: usize = 8;

/// Photos and a barcode waiting to go out with the next message. The shell keeps the image
/// bytes; here a photo is only its id.
#[derive(Debug, Default)]
pub struct Attachments {
    pub photos: Vec<String>,
    pub barcode: Option<Barcode>,
    problem: Option<AttachmentProblem>,
    preparation: Preparation,
    entry: Option<Entry>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AttachmentProblem {
    PhotoLimit,
    PhotoUnreadable,
}

impl AttachmentProblem {
    fn key(self) -> &'static str {
        match self {
            Self::PhotoLimit => "ChatPhotoLimit",
            Self::PhotoUnreadable => "ChatPhotoUnreadable",
        }
    }
}

#[derive(Debug, Default)]
enum Preparation {
    #[default]
    Idle,
    Preparing,
}

impl Preparation {
    fn is_preparing(&self) -> bool {
        matches!(self, Self::Preparing)
    }

    fn begin(&mut self) {
        *self = Self::Preparing;
    }

    /// Whether a preparation was still expected; a late reply belongs to an abandoned chat.
    fn finish(&mut self) -> bool {
        let was = self.is_preparing();
        *self = Self::Idle;
        was
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Barcode {
    pub code: String,
    pub name: Option<String>,
}

#[derive(Debug)]
struct Entry {
    text: String,
    error: Option<EntryError>,
    scanner: Scanner,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum EntryError {
    InvalidBarcode,
}

impl EntryError {
    fn key(self) -> &'static str {
        match self {
            Self::InvalidBarcode => "ChatErrorInvalidBarcode",
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum ChatAttachmentsEvent {
    PhotosChosen {
        count: u32,
    },
    RemovePhoto(String),
    ScanBarcode,
    TypeBarcode,
    Entry(String),
    SubmitEntry,
    CancelEntry,
    RemoveBarcode,
    Scanner(ScannerEvent),
    #[serde(skip)]
    #[facet(skip)]
    PhotosReady(ShellReply),
    #[serde(skip)]
    #[facet(skip)]
    Found(String, #[facet(opaque)] Reply<BarcodeLookup>),
}
pub type Event = ChatAttachmentsEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ChatAttachmentsView {
    pub photos: Vec<String>,
    pub barcode: Option<Barcode>,
    pub problem: Option<String>,
    pub preparing: bool,
    pub can_add_photos: bool,
    /// How many photos the next message still has room for.
    pub photo_room: u32,
    pub entry: Option<EntryView>,
}
pub type View = ChatAttachmentsView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct EntryView {
    pub text: String,
    pub error: Option<String>,
    pub scanner: Scanner,
}

impl Attachments {
    pub fn is_empty(&self) -> bool {
        self.photos.is_empty() && self.barcode.is_none()
    }

    pub fn is_busy(&self) -> bool {
        self.preparation.is_preparing()
    }

    /// Leaving the page gives up the camera.
    pub fn close_entry(&mut self) -> bool {
        let entry = self.entry.take();
        entry.is_some_and(|e| matches!(e.scanner, Scanner::Starting | Scanner::Scanning))
    }

    pub fn take(&mut self) -> (Vec<String>, Option<Barcode>) {
        self.problem = None;
        (std::mem::take(&mut self.photos), self.barcode.take())
    }

    /// Puts back what a cancelled message carried, in front of anything added since.
    pub fn restore(&mut self, photos: Vec<String>, barcode: Option<Barcode>) {
        self.photos.splice(0..0, photos);
        self.barcode = self.barcode.take().or(barcode);
    }

    fn room(&self, sent: usize) -> usize {
        PER_MESSAGE
            .saturating_sub(self.photos.len())
            .min(PER_CHAT.saturating_sub(sent + self.photos.len()))
    }

    pub fn can_add_photos(&self, sent: usize) -> bool {
        !self.preparation.is_preparing() && self.room(sent) > 0
    }

    pub fn update(&mut self, event: Event, sent: usize, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::PhotosChosen { count } if count > 0 && !self.preparation.is_preparing() => {
                if count as usize > self.room(sent) {
                    self.problem = Some(AttachmentProblem::PhotoLimit);
                    return Cmd::done();
                }
                self.preparation.begin();
                self.problem = None;
                return ask(ShellOp::PreparePhotos { limit: count }, Event::PhotosReady);
            }
            Event::PhotosChosen { .. } => {}
            Event::PhotosReady(reply) => {
                let (ids, problem) = match reply {
                    ShellReply::Photos { ids, unreadable } => (
                        ids,
                        (unreadable > 0).then_some(AttachmentProblem::PhotoUnreadable),
                    ),
                    _ => (Vec::new(), Some(AttachmentProblem::PhotoUnreadable)),
                };
                self.problem = problem;
                // A new chat started meanwhile, so nothing will ever send these.
                if !self.preparation.finish() {
                    return shell(ShellOp::ForgetPhotos(ids));
                }
                self.photos.extend(ids);
            }
            Event::RemovePhoto(id) => {
                self.photos.retain(|p| *p != id);
                self.problem = None;
                return shell(ShellOp::ForgetPhotos(vec![id]));
            }
            Event::ScanBarcode => {
                self.entry = Some(Entry {
                    text: String::new(),
                    error: None,
                    scanner: Scanner::Starting,
                });
                return shell(ShellOp::StartScanner);
            }
            Event::TypeBarcode => {
                self.entry = Some(Entry {
                    text: String::new(),
                    error: None,
                    scanner: Scanner::Idle,
                })
            }
            Event::Entry(text) => {
                if let Some(entry) = &mut self.entry {
                    entry.text = text;
                    entry.error = None;
                }
            }
            Event::SubmitEntry => {
                if let Some(entry) = &mut self.entry {
                    let code = digits(&entry.text);
                    if is_barcode(&code) {
                        return self.capture(code, ctx);
                    }
                    entry.error = Some(EntryError::InvalidBarcode);
                }
            }
            Event::CancelEntry => {
                self.entry = None;
                return shell(ShellOp::StopScanner);
            }
            Event::RemoveBarcode => self.barcode = None,
            Event::Found(code, reply) => {
                let name = reply
                    .map(|found| found.product.name)
                    .map_err(|e| ctx.failed(e))
                    .ok();
                if let Some(barcode) = self.barcode.as_mut().filter(|b| b.code == code) {
                    barcode.name = name;
                }
            }
            Event::Scanner(event) => {
                let Some(entry) = &mut self.entry else {
                    return Cmd::done();
                };
                match event {
                    ScannerEvent::Started => entry.scanner = Scanner::Scanning,
                    ScannerEvent::Stopped => entry.scanner = Scanner::Idle,
                    ScannerEvent::Failed(message) => {
                        entry.scanner = Scanner::Failed(
                            message.unwrap_or_else(|| ctx.t("FoodSearchErrorScannerStart")),
                        );
                    }
                    ScannerEvent::Detected(raw) => {
                        let code = digits(&raw);
                        if is_barcode(&code) {
                            return self.capture(code, ctx);
                        }
                    }
                }
            }
        }
        Cmd::done()
    }

    fn capture(&mut self, code: String, ctx: &Ctx) -> Cmd<Event> {
        self.entry = None;
        self.barcode = Some(Barcode {
            code: code.clone(),
            name: None,
        });
        shell(ShellOp::StopScanner).and(ctx.api.barcode(&code.clone(), |r| Event::Found(code, r)))
    }

    pub fn view(&self, ctx: &Ctx, supports_images: bool, sent: usize) -> View {
        View {
            photos: self.photos.clone(),
            barcode: self.barcode.clone(),
            problem: self.problem.map(|problem| ctx.t(problem.key())),
            preparing: self.preparation.is_preparing(),
            photo_room: self.room(sent) as u32,
            can_add_photos: supports_images && self.can_add_photos(sent),
            entry: self.entry.as_ref().map(|e| EntryView {
                text: e.text.clone(),
                error: e.error.map(|error| ctx.t(error.key())),
                scanner: e.scanner.clone(),
            }),
        }
    }
}
