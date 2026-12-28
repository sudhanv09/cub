module cub;
import std;
import libc;
import std::thread;

// Pictures shown below a line (CUB_INLINE_IMAGE). A file is read, decoded (stb_image: PNG,
// JPEG, GIF, BMP) and shrunk to the size it is shown at on a thread of its own, so drawing
// only copies pixels and a large photo never holds up typing. The caller asks with
// cub_image_info whether it is done.

extern fn char* stbi_load_from_memory(char* data, CInt len, CInt* w, CInt* h, CInt* channels, CInt want);
extern fn CInt stbi_info_from_memory(char* data, CInt len, CInt* w, CInt* h, CInt* channels);
extern fn void stbi_image_free(void* pixels);
extern fn CFile cub_fopen_regular(char* path);

const int MAX_IMAGES        = 255; // the slot takes 8 bits of a handle
const long IMAGE_FILE_MAX   = 64 * 1024 * 1024;
const long IMAGE_PIXELS_MAX = 64 * 1024 * 1024; // checked before decoding
const int IMAGE_SIDE_MAX    = 16384;

enum ImageState : int
{
  LOADING,
  READY,
  FAILED,
}

struct Image
{
  Thread thread;
  Atomic{int} state; // ImageState; w, h and pixels belong to the thread until it is not LOADING
  char* path;        // zero-terminated
  int max_w;
  int max_h;
  int w;
  int h;
  uint* pixels;      // 0xAARRGGBB, not premultiplied
}

struct ImageSlot
{
  Image* image;
  int gen;
}

ImageSlot[MAX_IMAGES] g_images;

// Handles are (gen << 8) | (slot + 1), so that a freed one never names a later picture.
fn Image* image_get(int id)
{
  int slot = (id & 0xFF) - 1;
  if (id <= 0 || slot < 0 || slot >= MAX_IMAGES || g_images[slot].gen != id >> 8) return null;
  return g_images[slot].image;
}

// The picture when it can be drawn, else null.
fn Image* image_ready(int id)
{
  Image* image = image_get(id);
  return image != null && image.state.load() == ImageState.READY.ordinal ? image : null;
}

fn uint image_u16(char[] d, sz at, bool little) @inline
{
  return little ? (uint)d[at] | (uint)d[at + 1] << 8 : (uint)d[at] << 8 | (uint)d[at + 1];
}

fn uint image_u32(char[] d, sz at, bool little) @inline
{
  uint a = image_u16(d, at, little);
  uint b = image_u16(d, at + 2, little);
  return little ? a | b << 16 : a << 16 | b;
}

// The EXIF orientation (1..8) of a JPEG file; 1, as stored, when it has none. Phones store
// photos as the sensor lies and say here how to turn them.
fn int jpeg_orientation(char[] d)
{
  if (d.len < 4 || d[0] != 0xFF || d[1] != 0xD8) return 1;
  sz pos = 2;
  while (pos + 4 <= d.len && d[pos] == 0xFF)
  {
    char marker = d[pos + 1];
    if (marker == 0xFF)
    {
      pos++;
      continue;
    }
    sz size = image_u16(d, pos + 2, false);
    if (marker == 0xDA || size < 2 || pos + 2 + size > d.len) return 1;
    if (marker == 0xE1 && size >= 16 && (String)d[pos + 4:6] == "Exif\0\0")
    {
      char[] tiff = d[pos + 10:size - 8];
      bool little = tiff[0] == 'I';
      sz ifd = image_u32(tiff, 4, little);
      if (ifd + 2 > tiff.len) return 1;
      sz count = image_u16(tiff, ifd, little);
      for (sz i = 0; i < count; i++)
      {
        sz entry = ifd + 2 + i * 12;
        if (entry + 12 > tiff.len) return 1;
        if (image_u16(tiff, entry, little) != 0x0112) continue;
        uint value = image_u16(tiff, entry + 8, little);
        return value >= 1 && value <= 8 ? (int)value : 1;
      }
      return 1;
    }
    pos += 2 + size;
  }
  return 1;
}

// The stored pixel shown at (x, y) of a w x h picture (as stored) turned by `orientation`.
fn sz oriented_index(int orientation, sz x, sz y, sz w, sz h) @inline
{
  switch (orientation)
  {
    case 2: return y * w + (w - 1 - x);
    case 3: return (h - 1 - y) * w + (w - 1 - x);
    case 4: return (h - 1 - y) * w + x;
    case 5: return x * w + y;
    case 6: return (h - 1 - x) * w + y;
    case 7: return (h - 1 - x) * w + (w - 1 - y);
    case 8: return x * w + (w - 1 - y);
    default: return y * w + x;
  }
}

// Turns rgba (w x h) and shrinks it into max_w x max_h, each pixel the mean of those it covers.
fn bool Image.shrink(&self, char* rgba, sz w, sz h, int orientation)
{
  sz full_w = orientation >= 5 ? h : w;
  sz full_h = orientation >= 5 ? w : h;
  double scale = 1.0;
  if ((double)self.max_w / full_w < scale) scale = (double)self.max_w / full_w;
  if ((double)self.max_h / full_h < scale) scale = (double)self.max_h / full_h;
  sz out_w = (sz)(full_w * scale);
  sz out_h = (sz)(full_h * scale);
  if (out_w < 1) out_w = 1;
  if (out_h < 1) out_h = 1;
  uint* out = (uint*)libc::malloc((usz)(out_w * out_h * 4));
  if (out == null) return false;
  for (sz y = 0; y < out_h; y++)
  {
    sz y0 = y * full_h / out_h;
    sz y1 = (y + 1) * full_h / out_h;
    for (sz x = 0; x < out_w; x++)
    {
      sz x0 = x * full_w / out_w;
      sz x1 = (x + 1) * full_w / out_w;
      ulong r, g, b, a;
      for (sz sy = y0; sy < y1; sy++)
      {
        for (sz sx = x0; sx < x1; sx++)
        {
          char* p = rgba + oriented_index(orientation, sx, sy, w, h) * 4;
          ulong alpha = p[3];
          r += p[0] * alpha;
          g += p[1] * alpha;
          b += p[2] * alpha;
          a += alpha;
        }
      }
      if (a == 0)
      {
        out[y * out_w + x] = 0;
        continue;
      }
      ulong half = a / 2;
      ulong n = (ulong)((y1 - y0) * (x1 - x0));
      out[y * out_w + x] = (uint)((a + n / 2) / n) << 24 | (uint)((r + half) / a) << 16
        | (uint)((g + half) / a) << 8 | (uint)((b + half) / a);
    }
  }
  self.w = (int)out_w;
  self.h = (int)out_h;
  self.pixels = out;
  return true;
}

// Runs on the picture's thread: libc's allocator only.
fn bool Image.decode(&self)
{
  CFile file = cub_fopen_regular(self.path);
  if (file == null) return false;
  defer libc::fclose(file);
  if (libc::fseek(file, 0, libc::SEEK_END) != 0) return false;
  long len = (long)libc::ftell(file);
  if (len <= 0 || len > IMAGE_FILE_MAX || libc::fseek(file, 0, libc::SEEK_SET) != 0) return false;
  char* data = (char*)libc::malloc((usz)len);
  if (data == null) return false;
  defer libc::free(data);
  if ((long)libc::fread(data, 1, (usz)len, file) != len) return false;

  CInt w, h, channels;
  if (stbi_info_from_memory(data, (CInt)len, &w, &h, &channels) == 0) return false;
  if (w <= 0 || h <= 0 || w > IMAGE_SIDE_MAX || h > IMAGE_SIDE_MAX || (long)w * h > IMAGE_PIXELS_MAX) return false;
  char* rgba = stbi_load_from_memory(data, (CInt)len, &w, &h, &channels, 4);
  if (rgba == null) return false;
  defer stbi_image_free(rgba);
  return self.shrink(rgba, w, h, jpeg_orientation(data[:(sz)len]));
}

fn int image_thread(void* arg)
{
  Image* image = (Image*)arg;
  image.state.store(image.decode() ? ImageState.READY.ordinal : ImageState.FAILED.ordinal);
  return 0;
}

fn int cub_image_load(char* path, long len, int max_w, int max_h) @export("cub_image_load")
{
  if (!api_path_valid(path, len) || max_w <= 0 || max_h <= 0) return CUB_E_INVALID;
  for (int slot = 0; slot < MAX_IMAGES; slot++)
  {
    ImageSlot* s = &g_images[slot];
    if (s.image != null) continue;
    Image* image = mem::new(Image);
    image.path = mem::new_array(char, (sz)len + 1).ptr;
    mem::copy(image.path, path, (sz)len);
    image.max_w = max_w;
    image.max_h = max_h;
    if (catch image.thread.create(&image_thread, image))
    {
      free(image.path);
      free(image);
      return CUB_E_IO;
    }
    s.gen = s.gen >= 0x7FFFFF ? 1 : s.gen + 1;
    s.image = image;
    return s.gen << 8 | (slot + 1);
  }
  return CUB_E_INVALID;
}

fn int cub_image_info(int id, int* out_w, int* out_h) @export("cub_image_info")
{
  Image* image = image_get(id);
  if (image == null) return CUB_E_BAD_HANDLE;
  int state = image.state.load();
  if (state == ImageState.LOADING.ordinal) return 0;
  if (state == ImageState.FAILED.ordinal) return CUB_E_IO;
  if (out_w != null) *out_w = image.w;
  if (out_h != null) *out_h = image.h;
  return 1;
}

fn int cub_image_free(int id) @export("cub_image_free")
{
  Image* image = image_get(id);
  if (image == null) return CUB_E_BAD_HANDLE;
  (void)image.thread.join();
  if (image.pixels != null) libc::free(image.pixels);
  free(image.path);
  free(image);
  g_images[(id & 0xFF) - 1].image = null;
  return CUB_OK;
}

// At exit. A picture still loading is left to its thread: a slow disk must not hold up the exit.
fn void images_free()
{
  foreach (i, &s : g_images)
  {
    if (s.image == null || s.image.state.load() == ImageState.LOADING.ordinal) continue;
    cub_image_free(s.gen << 8 | ((int)i + 1));
  }
}

// Draws the picture with its top left corner at (x, y).
fn void Renderer.draw_image(&self, Image* image, int x, int y, Clip clip)
{
  Clip c = self.bound(clip).meet({ x, y, x + image.w, y + image.h });
  for (int dy = c.y0; dy < c.y1; dy++)
  {
    uint* from = image.pixels + (sz)(dy - y) * image.w;
    uint* out = (uint*)self.pixels.ptr + (sz)dy * self.fb_w;
    for (int dx = c.x0; dx < c.x1; dx++)
    {
      uint px = from[dx - x];
      uint alpha = px >> 24;
      if (alpha == 0) continue;
      uint rgb = px | 0xFF000000;
      out[dx] = alpha == 255 ? rgb : blend_pixel(rgb, out[dx], alpha, true);
    }
  }
}
