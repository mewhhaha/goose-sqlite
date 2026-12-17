"""Audit SQLite file-format §1.5 against stock's independent dbstat walk."""
import struct


def audit(case, db):
    case.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
    image = db.serialize()
    case.assertEqual(db.execute("PRAGMA page_size").fetchone(),(4096,))
    pages,head,count = struct.unpack_from(">III",image,28)
    case.assertEqual(pages*4096,len(image))
    case.assertEqual(db.execute("PRAGMA freelist_count").fetchone(),(count,))
    active = [n for n, in db.execute("SELECT pageno FROM dbstat")]
    case.assertEqual(len(set(active)),len(active))
    free = set()
    while head:
        case.assertIn(head,range(2,pages+1))
        case.assertNotIn(head,free)
        free.add(head)
        off = (head-1)*4096
        head,n = struct.unpack_from(">II",image,off)
        case.assertLess(n,pages)
        for leaf in struct.unpack_from(f">{n}I",image,off+8):
            case.assertIn(leaf,range(2,pages+1))
            case.assertNotIn(leaf,free)
            free.add(leaf)
    case.assertEqual(len(free),count)
    case.assertEqual(free,set(range(1,pages+1))-set(active))
    return pages,free
