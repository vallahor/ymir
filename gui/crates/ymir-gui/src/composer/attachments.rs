//! Images that go with the next message: pasted (`on_input_paste`) or dropped PNG files, shown as
//! thumbnails; a press opens one in an `ImageZoom` preview.

use std::path::PathBuf;
use std::sync::Arc;

use rune::{El, Image, ImageCache, Pixels, SurfaceFit, Waker, el, row};
use rune_kit::{Button, ButtonVariant, ImageZoom, Kit, Preview};
use ymir_wire::Transport;

use crate::State;

const THUMB: f32 = 56.0;
/// The most images one message takes.
pub const IMAGES_MAX: usize = 8;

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
}

impl Attachments {
    pub fn items(&self) -> &[Attachment] {
        &self.items
    }

    /// Decodes later images with `waker`, so a thumbnail draws once it is ready.
    pub fn set_waker(&mut self, waker: Waker) {
        self.cache = Some(ImageCache::new(waker));
    }

    fn key(&mut self) -> Option<u32> {
        if self.items.len() >= IMAGES_MAX {
            return None;
        }
        self.next += 1;
        Some(self.next)
    }

    pub fn add_png(&mut self, name: &str, png: Vec<u8>) {
        let Some(key) = self.key() else {
            return;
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

    /// Dropped files: each PNG is read and attached.
    pub fn drop_files(&mut self, files: &[PathBuf]) {
        for path in files {
            if let Ok(png) = std::fs::read(path) {
                let name = path
                    .file_name()
                    .map_or_else(String::new, |n| n.to_string_lossy().into_owned());
                self.add_png(&name, png);
            }
        }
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
