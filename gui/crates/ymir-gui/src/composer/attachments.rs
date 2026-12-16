//! Images that go with the next message: pasted (`on_input_paste`) or dropped PNG files, shown as
//! thumbnails; a press opens one in an `ImageZoom` preview. A dropped file is read on its own
//! thread, never in the frame loop: the thread sends the bytes back and wakes the window.

use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, Sender};

use rune::{El, Image, ImageCache, Pixels, SurfaceFit, Waker, el, row};
use rune_kit::{Button, ButtonVariant, ImageZoom, Kit, Preview};
use ymir_wire::Transport;

use crate::State;

const THUMB: f32 = 56.0;
/// The most images one message takes.
pub const IMAGES_MAX: usize = 8;
/// The most PNG bytes one message takes, as `ui/app/Images.zig` caps a prompt: their base64 and
/// the text fit in one wire message.
pub const IMAGES_BYTES_MAX: usize = 2 * 1024 * 1024;
/// The first bytes of every PNG file.
const PNG_SIGNATURE: [u8; 8] = [0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];

/// A dropped file the reader thread read: its name and bytes, or why it could not.
type Loaded = Result<(String, Vec<u8>), String>;

pub struct Attachment {
    /// Stable while it shows; never reused.
    pub key: u32,
    pub name: String,
    /// The PNG bytes that go on the wire; empty for a scene's picture.
    png: Vec<u8>,
    pixels: Pixels,
    /// Keeps the decode alive while `pixels` fills.
    _image: Option<Image>,
}

#[derive(Default)]
pub struct Attachments {
    items: Vec<Attachment>,
    next: u32,
    cache: Option<ImageCache>,
    pub zoom: ImageZoom,
    /// The key of the image the preview shows.
    pub preview: Option<u32>,
    waker: Option<Waker>,
    /// The reader threads send here; `poll` takes it in the frame loop.
    loads: Option<(Sender<Loaded>, Receiver<Loaded>)>,
}

impl Attachments {
    pub fn items(&self) -> &[Attachment] {
        &self.items
    }

    /// Decodes later images with `waker`, so a thumbnail draws once it is ready.
    pub fn set_waker(&mut self, waker: Waker) {
        self.cache = Some(ImageCache::new(Arc::clone(&waker)));
        self.waker = Some(waker);
    }

    /// Gives a draft restored without a waker the waker of `from`, so its drops and
    /// thumbnails still wake the frame loop.
    pub fn adopt_waker(&mut self, from: &Attachments) {
        if self.waker.is_none()
            && let Some(waker) = &from.waker
        {
            self.set_waker(Arc::clone(waker));
        }
    }

    fn key(&mut self) -> Option<u32> {
        if self.items.len() >= IMAGES_MAX {
            return None;
        }
        self.next += 1;
        Some(self.next)
    }

    /// Attaches a PNG; refuses a ninth image, bytes that are not a PNG, and bytes over
    /// `IMAGES_BYTES_MAX` for the message.
    pub fn add_png(&mut self, name: &str, png: Vec<u8>) -> Result<(), String> {
        if !png.starts_with(&PNG_SIGNATURE) {
            return Err(format!("{name}: not a PNG image"));
        }
        let bytes: usize = self.items.iter().map(|a| a.png.len()).sum();
        if png.len() > IMAGES_BYTES_MAX.saturating_sub(bytes) {
            return Err(format!(
                "{name}: the images of one message take at most {} MiB",
                IMAGES_BYTES_MAX >> 20
            ));
        }
        let Some(key) = self.key() else {
            return Err(format!("at most {IMAGES_MAX} images per message"));
        };
        let cache = self
            .cache
            .get_or_insert_with(|| ImageCache::new(Arc::new(|| {})));
        let image = cache.load(png.clone());
        self.items.push(Attachment {
            key,
            name: name.to_owned(),
            png,
            pixels: image.pixels().clone(),
            _image: Some(image),
        });
        Ok(())
    }

    /// A picture without bytes, for a scene.
    pub fn add_pixels(&mut self, name: &str, pixels: Pixels) {
        if let Some(key) = self.key() {
            self.items.push(Attachment {
                key,
                name: name.to_owned(),
                png: Vec::new(),
                pixels,
                _image: None,
            });
        }
    }

    /// Dropped files: a thread reads them and `poll` attaches each one.
    pub fn drop_files(&mut self, files: &[PathBuf]) -> Result<(), String> {
        let (sender, _) = self.loads.get_or_insert_with(mpsc::channel);
        let sender = sender.clone();
        let waker = self.waker.clone();
        let files = files.to_vec();
        std::thread::Builder::new()
            .name("ymir-gui-drop".into())
            .spawn(move || {
                for path in files {
                    if sender.send(read_png(&path)).is_err() {
                        return;
                    }
                    if let Some(waker) = &waker {
                        waker();
                    }
                }
            })
            .map(drop)
            .map_err(|error| format!("cannot read the dropped files: {error}"))
    }

    /// Attaches what the reader threads sent; never blocks. The last error, for the notice.
    pub fn poll(&mut self) -> Option<Result<(), String>> {
        let mut loaded = Vec::new();
        if let Some((_, receiver)) = &self.loads {
            loaded.extend(receiver.try_iter());
        }
        let mut last = None;
        for load in loaded {
            let added = load.and_then(|(name, png)| self.add_png(&name, png));
            last = match (last, added) {
                (Some(Err(error)), Ok(())) => Some(Err(error)),
                (_, added) => Some(added),
            };
        }
        last
    }

    pub fn remove(&mut self, key: u32) {
        self.items.retain(|a| a.key != key);
        if self.preview == Some(key) {
            self.preview = None;
        }
    }

    pub fn clear(&mut self) {
        self.items.clear();
        self.preview = None;
    }

    /// The images of `turn/start`.
    pub fn wire(&self) -> Vec<ymir_wire::types::Image> {
        self.items
            .iter()
            .filter(|a| !a.png.is_empty())
            .map(|a| ymir_wire::types::Image::png(&a.png))
            .collect()
    }
}

/// The bytes of the file at `path`, at most `IMAGES_BYTES_MAX` of them; on the reader thread.
fn read_png(path: &Path) -> Loaded {
    let name = path
        .file_name()
        .map_or_else(String::new, |n| n.to_string_lossy().into_owned());
    let limit = u64::try_from(IMAGES_BYTES_MAX).unwrap_or(u64::MAX);
    let mut png = Vec::new();
    File::open(path)
        .and_then(|file| file.take(limit.saturating_add(1)).read_to_end(&mut png))
        .map_err(|error| format!("{name}: {error}"))?;
    if png.len() > IMAGES_BYTES_MAX {
        return Err(format!(
            "{name}: the images of one message take at most {} MiB",
            IMAGES_BYTES_MAX >> 20
        ));
    }
    Ok((name, png))
}

/// The thumbnails row; `None` without images.
pub fn thumbnails<T: Transport + 'static>(s: &State<T>, k: &Kit) -> Option<El> {
    let items = s.dock.attachments.items();
    if items.is_empty() {
        return None;
    }
    let mut strip = row()
        .key("attachments")
        .role("list")
        .label("Images")
        .gap(8.0);
    for a in items {
        let key = a.key;
        let thumb = el()
            .key("thumb")
            .role("button")
            .label(format!("Open {}", a.name))
            .size(THUMB, THUMB)
            .radius(k.radius.md)
            .fill(k.c.bg_deep)
            .pixels_fit(&a.pixels, SurfaceFit::Fit)
            .on_press(move |s: &mut State<T>| s.dock.attachments.preview = Some(key));
        let remove = Button::new("Remove")
            .variant(ButtonVariant::Ghost)
            .on_press(move |s: &mut State<T>| s.dock.attachments.remove(key))
            .build(k)
            .key("remove");
        strip = strip.child(
            row()
                .key(format!("attachment-{key}"))
                .role("listitem")
                .label(a.name.as_str())
                .gap(4.0)
                .center_y()
                .child(thumb)
                .child(remove),
        );
    }
    Some(strip)
}

/// The preview of the pressed thumbnail, for the overlay layer.
pub fn preview<T: Transport + 'static>(s: &State<T>, k: &Kit, window: (f32, f32)) -> Option<El> {
    let attachments = &s.dock.attachments;
    let key = attachments.preview?;
    let a = attachments.items.iter().find(|a| a.key == key)?;
    let (w, h) = a.pixels.size();
    let natural = [w.max(1) as f32, h.max(1) as f32];
    let picture = el().key("picture").pixels_fit(&a.pixels, SurfaceFit::Fit);
    Some(
        Preview::new(
            |s: &mut State<T>| &mut s.dock.attachments.zoom,
            natural,
            picture,
        )
        .on_close(|s: &mut State<T>, _| s.dock.attachments.preview = None)
        .build(&attachments.zoom, k, [window.0, window.1], false),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn png(bytes: usize) -> Vec<u8> {
        let mut png = PNG_SIGNATURE.to_vec();
        png.resize(bytes.max(PNG_SIGNATURE.len()), 0);
        png
    }

    /// Waits for the reader thread, then attaches what it sent.
    fn poll_after_read(a: &mut Attachments) -> Option<Result<(), String>> {
        let (_, receiver) = a.loads.as_ref().unwrap();
        let first = receiver.recv_timeout(Duration::from_secs(10)).unwrap();
        a.loads.as_ref().unwrap().0.send(first).unwrap();
        a.poll()
    }

    #[test]
    fn a_dropped_file_is_read_off_the_frame_loop_and_checked() {
        let dir = std::env::temp_dir().join(format!("ymir-gui-drop-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let good = dir.join("a.png");
        let text = dir.join("b.png");
        std::fs::write(&good, png(64)).unwrap();
        std::fs::write(&text, b"not a picture").unwrap();
        let mut a = Attachments::default();
        a.drop_files(std::slice::from_ref(&good)).unwrap();
        assert_eq!(poll_after_read(&mut a), Some(Ok(())));
        assert_eq!(a.items().len(), 1);
        a.drop_files(std::slice::from_ref(&text)).unwrap();
        assert_eq!(
            poll_after_read(&mut a),
            Some(Err("b.png: not a PNG image".into()))
        );
        assert_eq!(a.items().len(), 1);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn the_images_of_a_message_keep_under_the_byte_limit() {
        let mut a = Attachments::default();
        a.add_png("big", png(IMAGES_BYTES_MAX - 8)).unwrap();
        let error = a.add_png("more", png(16)).unwrap_err();
        assert!(error.contains("at most 2 MiB"), "{error}");
        assert_eq!(a.items().len(), 1);
    }
}
