CREATE TYPE public.seller_application_status AS ENUM ('pending', 'approved', 'rejected');

CREATE TABLE public.seller_applications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  store_name text NOT NULL CHECK (length(trim(store_name)) BETWEEN 2 AND 100),
  description text NOT NULL DEFAULT '' CHECK (length(description) <= 1500),
  contact_phone text NOT NULL CHECK (contact_phone ~ '^(\+62|62|0)8[0-9]{7,12}$'),
  store_address text NOT NULL CHECK (length(trim(store_address)) BETWEEN 10 AND 500),
  status public.seller_application_status NOT NULL DEFAULT 'pending',
  admin_note text CHECK (admin_note IS NULL OR length(admin_note) <= 500),
  reviewed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  reviewed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT ON public.seller_applications TO authenticated;
GRANT ALL ON public.seller_applications TO service_role;
ALTER TABLE public.seller_applications ENABLE ROW LEVEL SECURITY;
CREATE POLICY seller_applications_own_read ON public.seller_applications FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE POLICY seller_applications_admin_read ON public.seller_applications FOR SELECT TO authenticated USING (public.has_role(auth.uid(), 'admin'::public.app_role));
CREATE POLICY seller_applications_own_insert ON public.seller_applications FOR INSERT TO authenticated WITH CHECK (
  user_id = auth.uid() AND status = 'pending' AND admin_note IS NULL AND reviewed_by IS NULL AND reviewed_at IS NULL
  AND NOT EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = auth.uid() AND ur.role = 'seller'::public.app_role)
);
CREATE UNIQUE INDEX seller_applications_one_pending_per_user ON public.seller_applications(user_id) WHERE status = 'pending';

CREATE TABLE public.stores (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  application_id uuid NOT NULL UNIQUE REFERENCES public.seller_applications(id) ON DELETE RESTRICT,
  owner_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  name text NOT NULL CHECK (length(trim(name)) BETWEEN 2 AND 100),
  description text NOT NULL DEFAULT '' CHECK (length(description) <= 1500),
  contact_phone text NOT NULL CHECK (contact_phone ~ '^(\+62|62|0)8[0-9]{7,12}$'),
  store_address text NOT NULL CHECK (length(trim(store_address)) BETWEEN 10 AND 500),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.stores TO authenticated;
GRANT UPDATE (name, description, contact_phone, store_address) ON public.stores TO authenticated;
GRANT ALL ON public.stores TO service_role;
ALTER TABLE public.stores ENABLE ROW LEVEL SECURITY;
CREATE POLICY stores_owner_read ON public.stores FOR SELECT TO authenticated USING (owner_id = auth.uid());
CREATE POLICY stores_admin_read ON public.stores FOR SELECT TO authenticated USING (public.has_role(auth.uid(), 'admin'::public.app_role));
CREATE POLICY stores_owner_update ON public.stores FOR UPDATE TO authenticated USING (owner_id = auth.uid() AND is_active) WITH CHECK (owner_id = auth.uid() AND is_active);

CREATE OR REPLACE FUNCTION public.store_is_active(_store_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT _store_id IS NOT NULL AND EXISTS (SELECT 1 FROM public.stores s WHERE s.id = _store_id AND s.is_active)
$$;
REVOKE ALL ON FUNCTION public.store_is_active(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.store_is_active(uuid) TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.is_store_owner(_store_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT auth.uid() IS NOT NULL AND public.has_role(auth.uid(), 'seller'::public.app_role)
    AND EXISTS (SELECT 1 FROM public.stores s WHERE s.id = _store_id AND s.owner_id = auth.uid() AND s.is_active)
$$;
REVOKE ALL ON FUNCTION public.is_store_owner(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_store_owner(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.can_manage_store(_store_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT auth.uid() IS NOT NULL AND (public.has_role(auth.uid(), 'admin'::public.app_role) OR public.is_store_owner(_store_id))
$$;
REVOKE ALL ON FUNCTION public.can_manage_store(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_store(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_store_cards(_store_ids uuid[])
RETURNS TABLE (id uuid, name text, description text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT s.id, s.name, s.description FROM public.stores s
  WHERE cardinality(coalesce(_store_ids, ARRAY[]::uuid[])) <= 200
    AND s.is_active AND s.id = ANY(coalesce(_store_ids, ARRAY[]::uuid[]))
$$;
REVOKE ALL ON FUNCTION public.get_store_cards(uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_store_cards(uuid[]) TO anon, authenticated, service_role;

ALTER TABLE public.products ADD COLUMN store_id uuid REFERENCES public.stores(id) ON DELETE RESTRICT;
ALTER TABLE public.products ADD COLUMN image_path text;
CREATE INDEX products_store_id_idx ON public.products(store_id);

CREATE OR REPLACE FUNCTION public.guard_seller_product_write()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE expected_prefix text;
BEGIN
  IF public.has_role(auth.uid(), 'admin'::public.app_role) THEN RETURN NEW; END IF;
  IF auth.uid() IS NULL OR NEW.store_id IS NULL OR NOT public.is_store_owner(NEW.store_id) THEN
    RAISE EXCEPTION 'Produk hanya dapat dikelola oleh pemilik toko yang disetujui';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.store_id IS DISTINCT FROM OLD.store_id THEN RAISE EXCEPTION 'Pemilik toko produk tidak dapat diubah'; END IF;
  IF NEW.is_featured OR NEW.is_sample THEN RAISE EXCEPTION 'Penjual tidak dapat mengubah penanda admin'; END IF;
  IF NEW.image_path IS NULL THEN
    IF NEW.image_url IS NOT NULL THEN RAISE EXCEPTION 'Foto produk harus berasal dari penyimpanan toko'; END IF;
  ELSE
    expected_prefix := 'stores/' || NEW.store_id::text || '/';
    IF left(NEW.image_path, length(expected_prefix)) <> expected_prefix OR position('..' IN NEW.image_path) > 0
      OR NEW.image_url IS NULL OR position('/storage/v1/object/sign/product-images/' || NEW.image_path || '?token=' IN NEW.image_url) = 0 THEN
      RAISE EXCEPTION 'Foto produk tidak sesuai dengan toko';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER products_guard_seller_write BEFORE INSERT OR UPDATE ON public.products
FOR EACH ROW EXECUTE FUNCTION public.guard_seller_product_write();

CREATE OR REPLACE FUNCTION public.can_manage_product_image(_name text)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE segments text[]; store_id uuid;
BEGIN
  segments := string_to_array(coalesce(_name, ''), '/');
  IF cardinality(segments) < 3 OR segments[1] <> 'stores' THEN RETURN false; END IF;
  BEGIN store_id := segments[2]::uuid; EXCEPTION WHEN invalid_text_representation THEN RETURN false; END;
  RETURN public.can_manage_store(store_id);
END $$;
REVOKE ALL ON FUNCTION public.can_manage_product_image(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_product_image(text) TO authenticated, service_role;
CREATE POLICY product_images_seller_read ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'product-images' AND owner_id = auth.uid()::text AND public.can_manage_product_image(name));
CREATE POLICY product_images_seller_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'product-images' AND owner_id = auth.uid()::text AND public.can_manage_product_image(name));
CREATE POLICY product_images_seller_update ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'product-images' AND owner_id = auth.uid()::text AND public.can_manage_product_image(name))
  WITH CHECK (bucket_id = 'product-images' AND owner_id = auth.uid()::text AND public.can_manage_product_image(name));
CREATE POLICY product_images_seller_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'product-images' AND owner_id = auth.uid()::text AND public.can_manage_product_image(name));

DROP POLICY "products public read" ON public.products;
CREATE POLICY products_public_read ON public.products FOR SELECT TO anon, authenticated
  USING (is_active AND (store_id IS NULL OR public.store_is_active(store_id)));
CREATE POLICY products_seller_write ON public.products FOR ALL TO authenticated
  USING (store_id IS NOT NULL AND public.is_store_owner(store_id))
  WITH CHECK (store_id IS NOT NULL AND public.is_store_owner(store_id));

CREATE TABLE public.seller_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE RESTRICT,
  order_number text NOT NULL,
  store_name text NOT NULL,
  customer_name text NOT NULL,
  whatsapp text NOT NULL,
  address text NOT NULL,
  notes text,
  payment_method public.payment_method NOT NULL,
  subtotal integer NOT NULL CHECK (subtotal >= 0),
  status public.order_status NOT NULL DEFAULT 'pending',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (order_id, store_id)
);
GRANT SELECT ON public.seller_orders TO authenticated;
GRANT UPDATE (status) ON public.seller_orders TO authenticated;
GRANT ALL ON public.seller_orders TO service_role;
ALTER TABLE public.seller_orders ENABLE ROW LEVEL SECURITY;
CREATE POLICY seller_orders_related_read ON public.seller_orders FOR SELECT TO authenticated USING (
  public.has_role(auth.uid(), 'admin'::public.app_role) OR public.is_store_owner(store_id)
  OR EXISTS (SELECT 1 FROM public.orders o WHERE o.id = order_id AND o.user_id = auth.uid())
);
CREATE POLICY seller_orders_owner_update ON public.seller_orders FOR UPDATE TO authenticated
  USING (public.is_store_owner(store_id) OR public.has_role(auth.uid(), 'admin'::public.app_role))
  WITH CHECK (public.is_store_owner(store_id) OR public.has_role(auth.uid(), 'admin'::public.app_role));

ALTER TABLE public.order_items ADD COLUMN store_id uuid REFERENCES public.stores(id) ON DELETE SET NULL;
ALTER TABLE public.order_items ADD COLUMN seller_order_id uuid REFERENCES public.seller_orders(id) ON DELETE SET NULL;
UPDATE public.order_items oi SET store_id = p.store_id FROM public.products p WHERE oi.product_id = p.id AND p.store_id IS NOT NULL;
CREATE INDEX order_items_seller_order_id_idx ON public.order_items(seller_order_id);
CREATE POLICY order_items_seller_read ON public.order_items FOR SELECT TO authenticated
  USING (store_id IS NOT NULL AND public.is_store_owner(store_id));

CREATE TABLE public.wishlist (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(), UNIQUE (user_id, product_id)
);
GRANT SELECT, INSERT, DELETE ON public.wishlist TO authenticated;
GRANT ALL ON public.wishlist TO service_role;
ALTER TABLE public.wishlist ENABLE ROW LEVEL SECURITY;
CREATE POLICY wishlist_own_access ON public.wishlist FOR ALL TO authenticated USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());
CREATE INDEX wishlist_product_id_idx ON public.wishlist(product_id);

CREATE TABLE public.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  kind text NOT NULL CHECK (kind IN ('seller_application', 'seller_new_order', 'order_status', 'seller_order_status', 'product_back_in_stock', 'chat_message', 'chat_report')),
  title text NOT NULL CHECK (length(title) BETWEEN 1 AND 120),
  body text NOT NULL CHECK (length(body) <= 400),
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  read_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.notifications TO authenticated;
GRANT UPDATE (read_at) ON public.notifications TO authenticated;
GRANT ALL ON public.notifications TO service_role;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
CREATE POLICY notifications_own_read ON public.notifications FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE POLICY notifications_own_read_state ON public.notifications FOR UPDATE TO authenticated USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());
CREATE INDEX notifications_user_created_idx ON public.notifications(user_id, created_at DESC);
CREATE INDEX notifications_unread_idx ON public.notifications(user_id, created_at DESC) WHERE read_at IS NULL;

CREATE TABLE public.conversations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  buyer_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  order_id uuid REFERENCES public.orders(id) ON DELETE SET NULL,
  last_message_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(), UNIQUE (buyer_id, store_id, product_id)
);
GRANT SELECT, INSERT ON public.conversations TO authenticated;
GRANT ALL ON public.conversations TO service_role;
ALTER TABLE public.conversations ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.can_view_conversation(_conversation_id uuid)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE participant boolean;
BEGIN
  IF auth.uid() IS NULL THEN RETURN false; END IF;
  IF public.has_role(auth.uid(), 'admin'::public.app_role) THEN RETURN true; END IF;
  SELECT c.buyer_id = auth.uid() OR public.is_store_owner(c.store_id) INTO participant
    FROM public.conversations c WHERE c.id = _conversation_id;
  RETURN coalesce(participant, false);
END $$;
REVOKE ALL ON FUNCTION public.can_view_conversation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_view_conversation(uuid) TO authenticated, service_role;
CREATE POLICY conversations_participant_read ON public.conversations FOR SELECT TO authenticated USING (public.can_view_conversation(id));
CREATE POLICY conversations_buyer_insert ON public.conversations FOR INSERT TO authenticated WITH CHECK (
  buyer_id = auth.uid() AND EXISTS (SELECT 1 FROM public.products p WHERE p.id = product_id AND p.store_id = store_id AND p.is_active)
  AND NOT public.is_store_owner(store_id)
);

CREATE TABLE public.messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  sender_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (length(trim(body)) BETWEEN 1 AND 2000),
  read_at timestamptz,
  is_hidden boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT ON public.messages TO authenticated;
GRANT UPDATE (read_at) ON public.messages TO authenticated;
GRANT ALL ON public.messages TO service_role;
ALTER TABLE public.messages ENABLE ROW LEVEL SECURITY;
CREATE POLICY messages_participant_read ON public.messages FOR SELECT TO authenticated
  USING (public.can_view_conversation(conversation_id) AND (NOT is_hidden OR public.has_role(auth.uid(), 'admin'::public.app_role)));
CREATE POLICY messages_participant_insert ON public.messages FOR INSERT TO authenticated WITH CHECK (
  sender_id = auth.uid() AND EXISTS (SELECT 1 FROM public.conversations c WHERE c.id = conversation_id
    AND (c.buyer_id = auth.uid() OR public.is_store_owner(c.store_id)))
);
CREATE POLICY messages_recipient_read_update ON public.messages FOR UPDATE TO authenticated
  USING (sender_id <> auth.uid() AND public.can_view_conversation(conversation_id))
  WITH CHECK (sender_id <> auth.uid() AND public.can_view_conversation(conversation_id));
CREATE INDEX messages_conversation_created_idx ON public.messages(conversation_id, created_at);

CREATE TABLE public.conversation_reports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  order_id uuid REFERENCES public.orders(id) ON DELETE SET NULL,
  reporter_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  reason text NOT NULL CHECK (length(trim(reason)) BETWEEN 3 AND 100),
  details text NOT NULL CHECK (length(trim(details)) BETWEEN 5 AND 1500),
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'reviewing', 'resolved', 'dismissed')),
  admin_note text CHECK (admin_note IS NULL OR length(admin_note) <= 1000),
  reviewed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  reviewed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT ON public.conversation_reports TO authenticated;
GRANT ALL ON public.conversation_reports TO service_role;
ALTER TABLE public.conversation_reports ENABLE ROW LEVEL SECURITY;
CREATE POLICY conversation_reports_related_read ON public.conversation_reports FOR SELECT TO authenticated
  USING (reporter_id = auth.uid() OR public.has_role(auth.uid(), 'admin'::public.app_role));
CREATE POLICY conversation_reports_participant_insert ON public.conversation_reports FOR INSERT TO authenticated WITH CHECK (
  reporter_id = auth.uid() AND public.can_view_conversation(conversation_id)
  AND (order_id IS NULL OR EXISTS (SELECT 1 FROM public.orders o WHERE o.id = order_id AND o.user_id = auth.uid())
    OR EXISTS (SELECT 1 FROM public.seller_orders so WHERE so.order_id = order_id AND public.is_store_owner(so.store_id)))
);
CREATE INDEX conversation_reports_status_created_idx ON public.conversation_reports(status, created_at DESC);

CREATE OR REPLACE FUNCTION public.review_seller_application(_application_id uuid, _decision public.seller_application_status, _admin_note text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE application_row public.seller_applications%ROWTYPE; new_store_id uuid;
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN RAISE EXCEPTION 'Akses ditolak'; END IF;
  IF _decision NOT IN ('approved', 'rejected') OR length(coalesce(_admin_note, '')) > 500 THEN RAISE EXCEPTION 'Keputusan tidak valid'; END IF;
  SELECT * INTO application_row FROM public.seller_applications WHERE id = _application_id FOR UPDATE;
  IF NOT FOUND OR application_row.status <> 'pending' THEN RAISE EXCEPTION 'Pengajuan tidak ditemukan atau sudah ditinjau'; END IF;
  UPDATE public.seller_applications SET status = _decision, admin_note = nullif(trim(coalesce(_admin_note, '')), ''),
    reviewed_by = auth.uid(), reviewed_at = now(), updated_at = now() WHERE id = _application_id;
  IF _decision = 'approved' THEN
    INSERT INTO public.stores (application_id, owner_id, name, description, contact_phone, store_address)
    VALUES (application_row.id, application_row.user_id, application_row.store_name, application_row.description,
      application_row.contact_phone, application_row.store_address) RETURNING id INTO new_store_id;
    INSERT INTO public.user_roles (user_id, role) VALUES (application_row.user_id, 'seller'::public.app_role)
      ON CONFLICT (user_id, role) DO NOTHING;
  END IF;
  RETURN new_store_id;
END $$;
REVOKE ALL ON FUNCTION public.review_seller_application(uuid, public.seller_application_status, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_seller_application(uuid, public.seller_application_status, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.guard_seller_order_update()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.store_id IS DISTINCT FROM OLD.store_id
    OR NEW.order_number IS DISTINCT FROM OLD.order_number OR NEW.store_name IS DISTINCT FROM OLD.store_name
    OR NEW.customer_name IS DISTINCT FROM OLD.customer_name OR NEW.whatsapp IS DISTINCT FROM OLD.whatsapp
    OR NEW.address IS DISTINCT FROM OLD.address OR NEW.notes IS DISTINCT FROM OLD.notes
    OR NEW.payment_method IS DISTINCT FROM OLD.payment_method OR NEW.subtotal IS DISTINCT FROM OLD.subtotal
    OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN RAISE EXCEPTION 'Rincian pesanan penjual tidak dapat diubah'; END IF;
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN
    IF NOT public.is_store_owner(OLD.store_id) THEN RAISE EXCEPTION 'Akses ditolak'; END IF;
    IF NOT ((OLD.status = 'pending' AND NEW.status IN ('pending', 'processing'))
      OR (OLD.status = 'processing' AND NEW.status IN ('processing', 'shipped'))
      OR (OLD.status = 'shipped' AND NEW.status IN ('shipped', 'completed'))
      OR (OLD.status = 'completed' AND NEW.status = 'completed')) THEN RAISE EXCEPTION 'Perubahan status pesanan tidak diizinkan'; END IF;
  ELSIF NEW.status = 'cancelled' AND NOT EXISTS (SELECT 1 FROM public.orders o WHERE o.id = NEW.order_id AND o.status = 'cancelled') THEN
    RAISE EXCEPTION 'Batalkan pesanan utama sebelum membatalkan pesanan toko';
  END IF;
  NEW.updated_at = now(); RETURN NEW;
END $$;
CREATE TRIGGER seller_orders_guard_update BEFORE UPDATE ON public.seller_orders FOR EACH ROW EXECUTE FUNCTION public.guard_seller_order_update();

CREATE OR REPLACE FUNCTION public.create_store_seller_orders(_order_id uuid, _order_number text, _customer_name text, _whatsapp text, _address text, _notes text, _payment_method public.payment_method)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  WITH inserted AS (
    INSERT INTO public.seller_orders (order_id, store_id, order_number, store_name, customer_name, whatsapp, address, notes, payment_method, subtotal)
    SELECT _order_id, oi.store_id, _order_number, s.name, _customer_name, _whatsapp, _address, _notes, _payment_method, sum(oi.line_total)::integer
    FROM public.order_items oi JOIN public.stores s ON s.id = oi.store_id
    WHERE oi.order_id = _order_id AND oi.store_id IS NOT NULL GROUP BY oi.store_id, s.name RETURNING id, store_id
  )
  UPDATE public.order_items oi SET seller_order_id = inserted.id
  FROM inserted WHERE oi.order_id = _order_id AND oi.store_id = inserted.store_id;
END $$;
REVOKE ALL ON FUNCTION public.create_store_seller_orders(uuid, text, text, text, text, text, public.payment_method) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_store_seller_orders(uuid, text, text, text, text, text, public.payment_method) TO service_role;

CREATE OR REPLACE FUNCTION public.place_order(_customer_name text, _whatsapp text, _address text, _notes text, _payment_method public.payment_method, _items jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _order_id uuid; _order_number text; _subtotal integer := 0; _item jsonb; _product public.products%ROWTYPE; _quantity integer; _lines jsonb := '[]'::jsonb;
BEGIN
  IF length(trim(coalesce(_customer_name,''))) < 2 OR length(_customer_name) > 100 THEN RAISE EXCEPTION 'Nama tidak valid'; END IF;
  IF coalesce(_whatsapp,'') !~ '^(\+62|62|0)8[0-9]{7,12}$' THEN RAISE EXCEPTION 'Nomor WhatsApp tidak valid'; END IF;
  IF length(trim(coalesce(_address,''))) < 10 OR length(_address) > 500 THEN RAISE EXCEPTION 'Alamat tidak valid'; END IF;
  IF length(coalesce(_notes,'')) > 500 THEN RAISE EXCEPTION 'Catatan terlalu panjang'; END IF;
  IF jsonb_typeof(_items) <> 'array' OR jsonb_array_length(_items) = 0 OR jsonb_array_length(_items) > 50 THEN RAISE EXCEPTION 'Keranjang kosong atau tidak valid'; END IF;
  _order_number := 'WM-' || to_char(now() AT TIME ZONE 'Asia/Jakarta', 'YYMMDD') || '-' || upper(substr(md5(random()::text), 1, 6));
  INSERT INTO public.orders (order_number, user_id, customer_name, whatsapp, address, notes, payment_method, subtotal, total)
  VALUES (_order_number, auth.uid(), trim(_customer_name), _whatsapp, trim(_address), nullif(trim(coalesce(_notes,'')),''), _payment_method, 0, 0) RETURNING id INTO _order_id;
  FOR _item IN SELECT * FROM jsonb_array_elements(_items) LOOP
    _quantity := (_item->>'quantity')::integer;
    IF _quantity IS NULL OR _quantity < 1 OR _quantity > 999 THEN RAISE EXCEPTION 'Jumlah tidak valid'; END IF;
    SELECT * INTO _product FROM public.products p WHERE p.id = (_item->>'product_id')::uuid AND p.is_active
      AND (p.store_id IS NULL OR public.store_is_active(p.store_id)) FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Produk tidak ditemukan'; END IF;
    IF _product.stock < _quantity THEN RAISE EXCEPTION 'Stok % tidak mencukupi (tersisa %)', _product.name, _product.stock; END IF;
    UPDATE public.products SET stock = stock - _quantity, sold_count = sold_count + _quantity WHERE id = _product.id;
    INSERT INTO public.order_items (order_id, product_id, product_name, unit_price, quantity, line_total, store_id)
      VALUES (_order_id, _product.id, _product.name, _product.price, _quantity, _product.price * _quantity, _product.store_id);
    _subtotal := _subtotal + _product.price * _quantity;
    _lines := _lines || jsonb_build_object('name', _product.name, 'quantity', _quantity, 'unit_price', _product.price, 'line_total', _product.price * _quantity);
  END LOOP;
  UPDATE public.orders SET subtotal = _subtotal, total = _subtotal WHERE id = _order_id;
  PERFORM public.create_store_seller_orders(_order_id, _order_number, trim(_customer_name), _whatsapp, trim(_address), nullif(trim(coalesce(_notes,'')),''), _payment_method);
  RETURN jsonb_build_object('order_number', _order_number, 'subtotal', _subtotal, 'total', _subtotal, 'payment_method', _payment_method, 'customer_name', trim(_customer_name), 'items', _lines);
END $$;
REVOKE ALL ON FUNCTION public.place_order(text, text, text, text, public.payment_method, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.place_order(text, text, text, text, public.payment_method, jsonb) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.notify_seller_application()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO public.notifications (user_id, kind, title, body, payload)
  SELECT ur.user_id, 'seller_application', 'Pengajuan penjual baru', 'Pengajuan toko ' || NEW.store_name || ' menunggu pemeriksaan.', jsonb_build_object('application_id', NEW.id)
  FROM public.user_roles ur WHERE ur.role = 'admin'::public.app_role;
  RETURN NEW;
END $$;
CREATE TRIGGER seller_application_notification AFTER INSERT ON public.seller_applications FOR EACH ROW EXECUTE FUNCTION public.notify_seller_application();

CREATE OR REPLACE FUNCTION public.notify_new_seller_order()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE seller_id uuid;
BEGIN
  SELECT owner_id INTO seller_id FROM public.stores WHERE id = NEW.store_id;
  IF seller_id IS NOT NULL THEN
    INSERT INTO public.notifications (user_id, kind, title, body, payload)
    VALUES (seller_id, 'seller_new_order', 'Pesanan toko baru', 'Pesanan ' || NEW.order_number || ' sebesar Rp' || NEW.subtotal::text || ' perlu diproses.',
      jsonb_build_object('seller_order_id', NEW.id, 'order_id', NEW.order_id));
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER seller_order_new_notification AFTER INSERT ON public.seller_orders FOR EACH ROW EXECUTE FUNCTION public.notify_new_seller_order();

CREATE OR REPLACE FUNCTION public.notify_order_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE status_label text;
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status AND NEW.user_id IS NOT NULL THEN
    status_label := CASE NEW.status WHEN 'pending' THEN 'menunggu konfirmasi' WHEN 'processing' THEN 'diproses' WHEN 'shipped' THEN 'dikirim' WHEN 'completed' THEN 'selesai' WHEN 'cancelled' THEN 'dibatalkan' END;
    INSERT INTO public.notifications (user_id, kind, title, body, payload)
    VALUES (NEW.user_id, 'order_status', 'Status pesanan berubah', 'Pesanan ' || NEW.order_number || ' kini ' || status_label || '.', jsonb_build_object('order_id', NEW.id, 'status', NEW.status));
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER order_status_notification AFTER UPDATE OF status ON public.orders FOR EACH ROW EXECUTE FUNCTION public.notify_order_status();

CREATE OR REPLACE FUNCTION public.notify_seller_order_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE customer_id uuid; status_label text;
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    SELECT user_id INTO customer_id FROM public.orders WHERE id = NEW.order_id;
    IF customer_id IS NOT NULL AND NOT (NEW.status = 'cancelled' AND EXISTS (SELECT 1 FROM public.orders o WHERE o.id = NEW.order_id AND o.status = 'cancelled')) THEN
      status_label := CASE NEW.status WHEN 'pending' THEN 'menunggu konfirmasi' WHEN 'processing' THEN 'diproses' WHEN 'shipped' THEN 'dikirim' WHEN 'completed' THEN 'selesai' WHEN 'cancelled' THEN 'dibatalkan' END;
      INSERT INTO public.notifications (user_id, kind, title, body, payload)
      VALUES (customer_id, 'seller_order_status', 'Status kiriman toko berubah', 'Pesanan ' || NEW.order_number || ' dari ' || NEW.store_name || ' kini ' || status_label || '.',
        jsonb_build_object('seller_order_id', NEW.id, 'order_id', NEW.order_id, 'status', NEW.status));
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER seller_order_status_notification AFTER UPDATE OF status ON public.seller_orders FOR EACH ROW EXECUTE FUNCTION public.notify_seller_order_status();

CREATE OR REPLACE FUNCTION public.sync_seller_order_parent_cancel()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status = 'cancelled' AND OLD.status <> 'cancelled' THEN UPDATE public.seller_orders SET status = 'cancelled' WHERE order_id = NEW.id AND status <> 'cancelled'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER sync_seller_order_cancel AFTER UPDATE OF status ON public.orders FOR EACH ROW EXECUTE FUNCTION public.sync_seller_order_parent_cancel();

CREATE OR REPLACE FUNCTION public.notify_back_in_stock_trigger()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF OLD.stock = 0 AND NEW.stock > 0 AND NEW.is_active AND (NEW.store_id IS NULL OR public.store_is_active(NEW.store_id)) THEN
    INSERT INTO public.notifications (user_id, kind, title, body, payload)
    SELECT w.user_id, 'product_back_in_stock', 'Produk favorit tersedia kembali', NEW.name || ' kini tersedia.', jsonb_build_object('product_id', NEW.id, 'slug', NEW.slug)
    FROM public.wishlist w WHERE w.product_id = NEW.id;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER products_back_in_stock_notification AFTER UPDATE OF stock ON public.products FOR EACH ROW EXECUTE FUNCTION public.notify_back_in_stock_trigger();

CREATE OR REPLACE FUNCTION public.notify_chat_message()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE buyer uuid; seller uuid; recipient uuid;
BEGIN
  SELECT c.buyer_id, s.owner_id INTO buyer, seller FROM public.conversations c JOIN public.stores s ON s.id = c.store_id WHERE c.id = NEW.conversation_id;
  IF NEW.sender_id = buyer THEN recipient := seller; ELSE recipient := buyer; END IF;
  UPDATE public.conversations SET last_message_at = NEW.created_at, updated_at = now() WHERE id = NEW.conversation_id;
  IF recipient IS NOT NULL AND recipient <> NEW.sender_id THEN
    INSERT INTO public.notifications (user_id, kind, title, body, payload)
    VALUES (recipient, 'chat_message', 'Pesan baru', left(NEW.body, 160), jsonb_build_object('conversation_id', NEW.conversation_id));
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER chat_message_notification AFTER INSERT ON public.messages FOR EACH ROW EXECUTE FUNCTION public.notify_chat_message();

CREATE OR REPLACE FUNCTION public.notify_chat_report()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO public.notifications (user_id, kind, title, body, payload)
  SELECT ur.user_id, 'chat_report', 'Laporan percakapan baru', 'Ada laporan yang menunggu pemeriksaan.', jsonb_build_object('report_id', NEW.id)
  FROM public.user_roles ur WHERE ur.role = 'admin'::public.app_role;
  RETURN NEW;
END $$;
CREATE TRIGGER chat_report_notification AFTER INSERT ON public.conversation_reports FOR EACH ROW EXECUTE FUNCTION public.notify_chat_report();

CREATE OR REPLACE FUNCTION public.review_chat_report(_report_id uuid, _status text, _admin_note text DEFAULT NULL)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN RAISE EXCEPTION 'Akses ditolak'; END IF;
  IF _status NOT IN ('reviewing', 'resolved', 'dismissed') OR length(coalesce(_admin_note, '')) > 1000 THEN RAISE EXCEPTION 'Perubahan laporan tidak valid'; END IF;
  UPDATE public.conversation_reports SET status = _status, admin_note = nullif(trim(coalesce(_admin_note, '')), ''), reviewed_by = auth.uid(), reviewed_at = now(), updated_at = now()
  WHERE id = _report_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Laporan tidak ditemukan'; END IF;
  RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.review_chat_report(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_chat_report(uuid, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.moderate_chat_message(_message_id uuid, _hide boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN RAISE EXCEPTION 'Akses ditolak'; END IF;
  UPDATE public.messages SET is_hidden = _hide WHERE id = _message_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pesan tidak ditemukan'; END IF;
  RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.moderate_chat_message(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.moderate_chat_message(uuid, boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.mark_notification_read(_notification_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Masuk untuk melihat notifikasi'; END IF;
  UPDATE public.notifications SET read_at = coalesce(read_at, now()) WHERE id = _notification_id AND user_id = auth.uid();
  RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION public.mark_notification_read(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_notification_read(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.update_store_timestamp()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$ BEGIN NEW.updated_at = now(); RETURN NEW; END $$;
CREATE TRIGGER stores_updated_at BEFORE UPDATE ON public.stores FOR EACH ROW EXECUTE FUNCTION public.update_store_timestamp();
CREATE OR REPLACE FUNCTION public.set_seller_application_timestamp()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$ BEGIN NEW.updated_at = now(); RETURN NEW; END $$;
CREATE TRIGGER seller_applications_updated_at BEFORE UPDATE ON public.seller_applications FOR EACH ROW EXECUTE FUNCTION public.set_seller_application_timestamp();

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'notifications') THEN
    EXECUTE 'ALTER PUBLICATION supabase_realtime ADD TABLE public.notifications';
  END IF;
END $$;