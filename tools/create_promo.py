"""Compose GitHub artwork from the supplied real product screenshots."""
from pathlib import Path
import argparse
from PIL import Image, ImageDraw, ImageFont, ImageFilter

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'docs' / 'images'
BLUE = '#1478EF'
INK = '#142D4A'
MUTED = '#607893'


def font(size, bold=False):
    return ImageFont.truetype('C:/Windows/Fonts/Dengb.ttf' if bold else 'C:/Windows/Fonts/Deng.ttf', size, layout_engine=ImageFont.Layout.BASIC)


def canvas(size):
    im = Image.new('RGB', size)
    draw = ImageDraw.Draw(im)
    for y in range(size[1]):
        a = y / size[1]
        draw.line((0, y, size[0], y), fill=(int(247-16*a), int(250-10*a), int(255-3*a)))
    return im


def text(im, xy, value, size, fill=INK, bold=False):
    ImageDraw.Draw(im).text(xy, value, font=font(size, bold), fill=fill)


def card(im, box, radius=36, fill='white', shadow=True):
    if shadow:
        layer = Image.new('RGBA', im.size)
        ImageDraw.Draw(layer).rounded_rectangle((box[0], box[1]+16, box[2], box[3]+16), radius, fill=(28,70,110,35))
        im.paste(Image.alpha_composite(Image.new('RGBA', im.size), layer.filter(ImageFilter.GaussianBlur(28))), (0,0), layer.filter(ImageFilter.GaussianBlur(28)))
    ImageDraw.Draw(im).rounded_rectangle(box, radius, fill=fill, outline='#D6E3F3', width=2)


def screenshot(im, source, xy, width, radius=20):
    height = round(source.height * width / source.width)
    source = source.resize((width, height), Image.Resampling.LANCZOS).convert('RGB')
    mask = Image.new('L', source.size)
    ImageDraw.Draw(mask).rounded_rectangle((0,0,width,height), radius, fill=255)
    im.paste(source, xy, mask)
    return height


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--phone', type=Path, required=True)
    p.add_argument('--desktop', type=Path, required=True)
    args = p.parse_args()
    phone = Image.open(args.phone).convert('RGB')
    desktop = Image.open(args.desktop).convert('RGB')
    icon = Image.open(ROOT/'companion/assets/app.png').convert('RGBA')
    OUT.mkdir(parents=True, exist_ok=True)
    hero = canvas((2400,1600))
    hero.paste(icon.resize((90,90),Image.Resampling.LANCZOS),(82,62),icon.resize((90,90),Image.Resampling.LANCZOS))
    text(hero,(194,70),'近传',54,bold=True)
    text(hero,(348,92),'NearTransfer',30,MUTED)
    text(hero,(80,188),'文件，在你身边。',124,bold=True)
    text(hero,(87,352),'iPhone 与 Windows，轻松接力。',44,MUTED)
    for x,label in [(88,'局域网自动发现'),(505,'原文件直传'),(850,'断点续传'),(1150,'文字与图片接力')]:
        ImageDraw.Draw(hero).ellipse((x,445,x+10,455),fill=BLUE)
        text(hero,(x+26,423),label,30,MUTED)
    text(hero,(100,505),'WINDOWS',25,BLUE,True)
    card(hero,(80,566,1780,1570),28)
    screenshot(hero,desktop,(92,578),1676,20)
    text(hero,(1870,450),'iPHONE',25,BLUE,True)
    pw=430; ph=round(phone.height*pw/phone.width)
    card(hero,(1850,516,1850+pw+24,516+ph+24),60,fill='#263C55')
    screenshot(hero,phone,(1862,528),pw,48)
    ImageDraw.Draw(hero).rounded_rectangle((1998,542,2154,572),15,fill='#102033')
    hero.save(OUT/'neartransfer-hero.png',optimize=True)

    clip = canvas((2400,1320))
    text(clip,(90,68),'剪贴板，也能接力。',106,bold=True)
    text(clip,(96,220),'文字或图片，从 iPhone 到电脑。',42,MUTED)
    text(clip,(100,347),'手机复制',33,BLUE,True)
    text(clip,(1290,347),'电脑直接粘贴',33,BLUE,True)
    card(clip,(80,418,1170,1000),40)
    crop=phone.crop((60,610,1230,1020))
    screenshot(clip,crop,(113,506),1024,26)
    text(clip,(130,895),'首页按钮，随手发送或获取。',32,MUTED)
    card(clip,(1230,418,2320,1000),40)
    # Keep actual desktop controls, names and success status visible.
    screenshot(clip,desktop.crop((375,250,2480,445)),(1260,495),1030,18)
    text(clip,(1300,690),'复制  →  运行快捷指令  →  电脑粘贴',33,INK,True)
    text(clip,(1300,780),'获取剪贴板 → 发送手机剪贴板到电脑',30,BLUE)
    text(clip,(1300,895),'快捷指令后台执行，无需切换到近传。',30,MUTED)
    text(clip,(96,1100),'先配对一次，之后一直记得。',50,bold=True)
    text(clip,(100,1205),'电脑保持运行 · 图片最高 128 MB / 1 亿像素 · 需使用新版双端',28,MUTED)
    clip.save(OUT/'clipboard-relay.png',optimize=True)
    # GitHub social preview: concise text, product icon, generous safe edges.
    social=canvas((1280,640))
    social.paste(icon.resize((118,118),Image.Resampling.LANCZOS),(78,64),icon.resize((118,118),Image.Resampling.LANCZOS))
    text(social,(226,80),'近传  NearTransfer',54,bold=True)
    text(social,(76,253),'文件，在你身边。',92,bold=True)
    text(social,(83,405),'iPhone  ↔  Windows',42,BLUE,True)
    text(social,(84,517),'局域网直传  /  断点续传  /  剪贴板接力',30,MUTED)
    social.save(OUT/'social-preview.png',optimize=True)
    print(OUT)


if __name__=='__main__':
    main()
