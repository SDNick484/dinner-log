"""The detail page gives each gallery photo its size, so the page keeps its space while the photo loads."""
import os
import re

from PIL import Image

from test_app import ROOT, load_app, text
from test_photos import jpeg_with


def log_photo(a, size=(4000, 3000)):
    """A dinner with one photo; returns (client, its page, the full photo's path)."""
    c = a.app.test_client()
    loc = c.post("/new", data={"name": "Pie", "photos": (jpeg_with(size), "a.jpg")},
                 content_type="multipart/form-data").headers["Location"]
    (full,) = [n for n in os.listdir(a.PHOTO_DIR) if not n.endswith("-t.jpg")]
    return c, loc, os.path.join(a.PHOTO_DIR, full)


def gallery_img(html):
    (tag,) = re.findall(r'<img src="/photos/[^>]*>', html)
    return tag


def test_detail_photo_has_the_stored_files_size(tmp_path):
    c, loc, path = log_photo(load_app(tmp_path), (3000, 4000))
    assert Image.open(path).size == (1200, 1600)
    tag = gallery_img(text(c.get(loc)))
    assert ' width="1200"' in tag and ' height="1600"' in tag


def test_missing_or_unreadable_photo_still_renders_without_a_size(tmp_path):
    c, loc, path = log_photo(load_app(tmp_path))
    with open(path, "rb") as f:
        good = f.read()
    with open(path, "wb") as f:
        f.write(b"not a photo")
    resp = c.get(loc)
    assert resp.status_code == 200
    assert "width=" not in gallery_img(text(resp)) and "height=" not in gallery_img(text(resp))
    sof = good.index(b"\xff\xc0") + 5                # the header's height and width: claim 65535 x 65535
    with open(path, "wb") as f:
        f.write(good[:sof] + b"\xff" * 4 + good[sof + 4:])
    resp = c.get(loc)
    assert resp.status_code == 200 and "width=" not in gallery_img(text(resp))
    os.remove(path)
    resp = c.get(loc)
    assert resp.status_code == 200 and "width=" not in gallery_img(text(resp))
    with open(path, "wb") as f:                      # put back (a restored backup): the failure was not remembered
        f.write(good)
    assert ' width="1600"' in gallery_img(text(c.get(loc)))


def test_the_header_is_read_once_per_photo(tmp_path, monkeypatch):
    a = load_app(tmp_path)
    c, loc, path = log_photo(a)
    opened, real = [], Image.open

    def counting(fp, *args, **kwargs):
        opened.append((fp, kwargs.get("formats")))
        return real(fp, *args, **kwargs)

    monkeypatch.setattr(a.Image, "open", counting)
    c.get(loc)
    c.get(loc)
    assert opened == [(path, ("JPEG",))]             # once for two views, and only as what the app itself stores


def test_the_size_sets_the_shape_and_not_the_height():
    """Without height: auto the attribute would win over width: 100% and stretch every photo."""
    with open(os.path.join(ROOT, "static", "style.css"), encoding="utf-8") as f:
        (rule,) = re.findall(r"^\.gallery img \{([^}]*)\}", f.read(), re.M)
    assert "width: 100%" in rule and "height: auto" in rule
