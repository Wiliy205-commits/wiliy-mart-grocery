# Rencana: Marketplace Wiliy Mart

## Yang akan dibangun
- Pusat Penjual dengan pengajuan toko, persetujuan admin, pengelolaan produk/stok, pesanan per toko, dan ringkasan penjualan kotor.
- Wishlist, kotak notifikasi pribadi, dan percakapan pembeli–penjual dengan status baca serta laporan yang dapat dimoderasi admin.
- Unggah foto produk privat dan tombol penyempurnaan AI untuk latar/pencahayaan, dengan pratinjau sebelum foto dipakai.
- Navigasi dan halaman mobile/desktop terhubung ke akun pelanggan serta area admin yang sudah ada.

## Keamanan dan data
- Tambahkan tabel pengajuan penjual, toko, pesanan per toko, wishlist, notifikasi, percakapan, pesan, dan laporan; gunakan RLS, GRANT eksplisit, serta pemeriksaan role/store-owner.
- Produk lama tetap menjadi inventaris Wiliy Mart; produk penjual memperoleh pemilik toko. Checkout aman yang ada tetap menentukan harga/stok, lalu mengelompokkan barang ke pesanan toko tanpa mempercayai nilai dari browser.
- Role pelanggan tetap utuh; hanya persetujuan admin yang dapat memberi kemampuan penjual. Notifikasi dan percakapan dibatasi untuk akun terkait; admin mendapat akses moderasi.
- Foto tetap di penyimpanan privat. AI Gateway dipanggil hanya dari server, hasilnya disimpan privat, dan penjual dapat meninjau sebelum menyimpan.

## Tahapan
1. Tambahkan skema dan aturan akses tanpa menghapus alur atau data yang ada.
2. Buat fungsi aman untuk pengajuan/persetujuan, produk, pesanan per toko, wishlist, notifikasi, percakapan, laporan, dan foto AI.
3. Hubungkan halaman penjual, panel persetujuan/moderasi admin, wishlist, inbox, serta tombol chat dan foto AI pada halaman terkait.
4. Uji aturan kepemilikan lintas akun, alur pengajuan sampai pesanan, restok/notifikasi, chat dan laporan; perbaiki tampilan seluler.

## Batasan
- Tidak mengubah metode pembayaran, data rekening, atau perilaku checkout lama selain pengelompokan pesanan per toko.
- Tidak menghapus produk, pesanan, halaman, maupun akses admin yang sudah ada; tidak memublikasikan perubahan tanpa persetujuan.
- Ringkasan penjual akan menyebut nilai penjualan sebagai pendapatan kotor, bukan saldo/pencairan.