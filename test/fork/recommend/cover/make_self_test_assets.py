"""Makes the image and the expected embedding of the self-test of a cover model, see RecCoverModelSpec.

Usage: make_self_test_assets.py <id of the model> <model.onnx> <output directory>
Needs numpy, pillow and onnxruntime. The preprocessing is the offline reference one. The image is the same for all models.
"""
import os
import sys

import numpy as np
import onnxruntime as ort
from PIL import Image, ImageDraw

SIZE = 384
INPUT = 'input'

# id: mean, std, output, same as in rec_cover_spec.dart
MODELS = {
    'anime_ages_mnv3_384': ([0.5] * 3, [0.5] * 3, 'feat'),
    'animetimm_mnv4s_384': ([0.485, 0.456, 0.406], [0.229, 0.224, 0.225], 'embedding'),
}


def draw():
    """Gradients, shapes and lines, exactly SIZE x SIZE so that nothing is resized"""
    y, x = np.mgrid[0:SIZE, 0:SIZE].astype(np.float32) / (SIZE - 1)
    background = np.stack([255 * x, 255 * y, 255 * (1 - (x + y) / 2)], axis=-1)
    im = Image.fromarray(background.round().astype(np.uint8), 'RGB')
    d = ImageDraw.Draw(im)
    d.ellipse((60, 40, 220, 200), fill=(250, 220, 200), outline=(30, 20, 40), width=5)
    d.ellipse((100, 95, 125, 125), fill=(40, 60, 160))
    d.ellipse((155, 95, 180, 125), fill=(40, 60, 160))
    d.arc((115, 125, 165, 170), 20, 160, fill=(160, 30, 50), width=4)
    d.polygon([(250, 60), (350, 110), (290, 200)], fill=(240, 80, 120), outline=(0, 0, 0))
    d.rectangle((40, 240, 180, 350), fill=(70, 160, 110), outline=(255, 255, 255), width=6)
    for i in range(8):
        d.line((200, 230 + 18 * i, 360, 250 + 14 * i), fill=(20 * i, 30, 255 - 25 * i), width=3)
    return im


def load_square(im):
    """Same as load_square of the offline scripts: long side to SIZE, centred on white"""
    if im.mode in ('RGBA', 'LA', 'PA') or 'transparency' in im.info:
        im = im.convert('RGBA')
        bg = Image.new('RGBA', im.size, (255,) * 4)
        bg.alpha_composite(im)
        im = bg
    im = im.convert('RGB')
    w, h = im.size
    r = SIZE / max(w, h)
    nw, nh = max(1, round(w * r)), max(1, round(h * r))
    if (nw, nh) != (w, h):
        im = im.resize((nw, nh), Image.BILINEAR)
    canvas = Image.new('RGB', (SIZE, SIZE), (255, 255, 255))
    canvas.paste(im, ((SIZE - nw) // 2, (SIZE - nh) // 2))
    return np.asarray(canvas, dtype=np.float32) / 255.


def main(name, model, out):
    mean, std, output = MODELS[name]
    png = os.path.join(out, 'self_test.png')
    draw().save(png, optimize=True)
    nchw = ((load_square(Image.open(png)) - np.array(mean, np.float32)) / np.array(std, np.float32)).transpose(2, 0, 1)[None].astype(np.float32)

    session = ort.InferenceSession(model, providers=['CPUExecutionProvider'])
    vector = session.run([output], {INPUT: nchw})[0][0].astype(np.float32)
    vector /= np.linalg.norm(vector)
    path = os.path.join(out, name + '_self_test.f32')
    vector.astype('<f4').tofile(path)

    again = session.run([output], {INPUT: nchw})[0][0]
    stored = np.fromfile(path, '<f4')
    print('dim', len(stored), 'max |x|', np.abs(stored).max(), 'cosine', float(again @ stored / np.linalg.norm(again) / np.linalg.norm(stored)))


if __name__ == '__main__':
    main(*sys.argv[1:4])
