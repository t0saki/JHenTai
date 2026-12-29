"""Makes the image and the expected embedding of the self-test of a cover model, see RecCoverModelSpec.

Usage: make_self_test_assets.py <id of the model> <model.onnx> <output directory>
Needs numpy, pillow and onnxruntime. The preprocessing is the offline reference one. Models with the same input size share the image.
"""
import os
import sys

import numpy as np
import onnxruntime as ort
from PIL import Image, ImageDraw

HALF = ([0.5] * 3, [0.5] * 3)
IMAGENET = ([0.485, 0.456, 0.406], [0.229, 0.224, 0.225])

# id: size, image, (mean, std), BGR, input, output, same as in rec_cover_spec.dart
MODELS = {
    'anime_ages_mnv3_384': (384, 'self_test.png', HALF, False, 'input', 'feat'),
    'animetimm_mnv4s_384': (384, 'self_test.png', IMAGENET, False, 'input', 'embedding'),
    'animetimm_mnv3l_384': (384, 'self_test.png', IMAGENET, False, 'input', 'embedding'),
    'wd_vit_v3_224': (224, 'self_test_224.png', HALF, True, 'x', 'y'),
}


def draw(size):
    """Gradients, shapes and lines, exactly size x size so that nothing is resized. The numbers are those for 384."""
    y, x = np.mgrid[0:size, 0:size].astype(np.float32) / (size - 1)
    background = np.stack([255 * x, 255 * y, 255 * (1 - (x + y) / 2)], axis=-1)
    im = Image.fromarray(background.round().astype(np.uint8), 'RGB')
    d = ImageDraw.Draw(im)

    def at(*values):
        return tuple(round(value * size / 384) for value in values)

    d.ellipse(at(60, 40, 220, 200), fill=(250, 220, 200), outline=(30, 20, 40), width=5)
    d.ellipse(at(100, 95, 125, 125), fill=(40, 60, 160))
    d.ellipse(at(155, 95, 180, 125), fill=(40, 60, 160))
    d.arc(at(115, 125, 165, 170), 20, 160, fill=(160, 30, 50), width=4)
    d.polygon([at(250, 60), at(350, 110), at(290, 200)], fill=(240, 80, 120), outline=(0, 0, 0))
    d.rectangle(at(40, 240, 180, 350), fill=(70, 160, 110), outline=(255, 255, 255), width=6)
    for i in range(8):
        d.line(at(200, 230 + 18 * i, 360, 250 + 14 * i), fill=(20 * i, 30, 255 - 25 * i), width=3)
    return im


def load_square(im, size):
    """Same as load_square of the offline scripts: long side to size, centred on white"""
    if im.mode in ('RGBA', 'LA', 'PA') or 'transparency' in im.info:
        im = im.convert('RGBA')
        bg = Image.new('RGBA', im.size, (255,) * 4)
        bg.alpha_composite(im)
        im = bg
    im = im.convert('RGB')
    w, h = im.size
    r = size / max(w, h)
    nw, nh = max(1, round(w * r)), max(1, round(h * r))
    if (nw, nh) != (w, h):
        im = im.resize((nw, nh), Image.BILINEAR)
    canvas = Image.new('RGB', (size, size), (255, 255, 255))
    canvas.paste(im, ((size - nw) // 2, (size - nh) // 2))
    return np.asarray(canvas, dtype=np.float32) / 255.


def main(name, model, out):
    size, image, (mean, std), is_bgr, input_name, output_name = MODELS[name]
    png = os.path.join(out, image)
    draw(size).save(png, optimize=True)
    pixels = load_square(Image.open(png), size)
    if is_bgr:
        pixels = pixels[:, :, ::-1]
    nchw = ((pixels - np.array(mean, np.float32)) / np.array(std, np.float32)).transpose(2, 0, 1)[None].astype(np.float32)

    session = ort.InferenceSession(model, providers=['CPUExecutionProvider'])
    vector = session.run([output_name], {input_name: nchw})[0][0].astype(np.float32)
    vector /= np.linalg.norm(vector)
    path = os.path.join(out, name + '_self_test.f32')
    vector.astype('<f4').tofile(path)

    again = session.run([output_name], {input_name: nchw})[0][0]
    stored = np.fromfile(path, '<f4')
    print(name, 'dim', len(stored), 'max |x|', np.abs(stored).max(), 'cosine',
          float(again @ stored / np.linalg.norm(again) / np.linalg.norm(stored)))


if __name__ == '__main__':
    main(*sys.argv[1:4])
