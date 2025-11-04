module TakeoffMVP
  EXTENSION_NAME = 'Takeoff MVP'.freeze
  DKEY           = 'Takeoff'.freeze        # per-entity attributes
  MDKEY          = 'Takeoff_Model'.freeze  # model-level attributes (index)
  @__attached ||= {}
  
  def self.attach_model_once(model)
    return unless model&.valid?
    return if @__attached[model.object_id]
    @__attached[model.object_id] = true
    @model_obs ||= ModelObs.new
    model.add_observer(@model_obs)

    # Seed catalog for older models (idempotent)
    begin
      Catalog.migrate_if_needed(model)
    rescue
    end

    AutoIndex.rebuild!(model)
  end

  # ------------------------------
  # Utilities
  # ------------------------------
  module Util
    module_function

    # ---- Measure → Unit (ENFORCED)
    def unit_for(measure_sym)
      case measure_sym.to_sym
      when :area, :material_area then 'sf'
      when :length               then 'lf'
      when :volume               then 'cf'
      when :count                then 'ea'
      else 'ea'
      end
    end

    def entities_of(entity)
      case entity
      when Sketchup::Model
        entity.entities
      when Sketchup::Group, Sketchup::ComponentInstance
        entity.definition.entities
      else
        nil
      end
    end

    # Depth-first traversal with accumulated transform (xf maps local->model space)
    def each_entity_with_xform(root, xform = Geom::Transformation.new, &block)
      stack = [[root, xform]]
      seen  = {}
      while (pair = stack.pop)
        ent, xf = pair
        next unless ent&.valid?
        next if seen[ent.object_id]
        seen[ent.object_id] = true

        block.call(ent, xf)

        ents = entities_of(ent)
        next unless ents

        next_xf =
          case ent
          when Sketchup::Group, Sketchup::ComponentInstance
            xf * ent.transformation
          else
            xf
          end

        ents.each do |child|
          next unless child.is_a?(Sketchup::Group) ||
                      child.is_a?(Sketchup::ComponentInstance) ||
                      child.is_a?(Sketchup::Face) ||
                      child.is_a?(Sketchup::Edge)
          stack << [child, next_xf]
        end
      end
    end

    # -------- Attribute storage on entities
    def items_for(entity)
      dict = entity.attribute_dictionary(DKEY, false)
      return [] unless dict
      raw = dict['items_json']
      return [] unless raw.is_a?(String) && !raw.empty?
      JSON.parse(raw, symbolize_names: true)
    rescue JSON::ParserError
      []
    end

    def set_items(entity, arr)
      dict = entity.attribute_dictionary(DKEY, true)
      dict['items_json'] = JSON.generate(arr)
    end

    def add_item(entity, item_hash)
      arr = items_for(entity)
      arr << item_hash
      set_items(entity, arr)
    end

    def remove_item_from_entity(entity, item_id)
      arr = items_for(entity)
      arr.reject! { |it| it[:item_id] == item_id }
      set_items(entity, arr)
    end

    # -------- Geometry primitives
    def face_area(face, xform, only_material: nil)
      return 0.0 unless face.valid?
      if only_material
        mat = face.material&.display_name
        return 0.0 unless mat && mat == only_material
      end
      face.area(xform).to_f # sq in
    end

    def edge_length(edge, xform, only_material: nil)
      return 0.0 unless edge.valid?
      if only_material
        mat = edge.material&.display_name
        return 0.0 unless mat && mat == only_material
      end
      p1 = edge.start.position.transform(xform)
      p2 = edge.end.position.transform(xform)
      p1.distance(p2).to_f # inches
    end

    def entity_volume(entity)
      return 0.0 unless entity.respond_to?(:volume)
      v = entity.volume
      v.is_a?(Numeric) ? v.to_f : 0.0 # cubic inches
    end

    # -------- Units conversion (based on ENFORCED unit_for)
    def to_unit(qty_raw, measure)
      case measure.to_sym
      when :length               then qty_raw / 12.0      # in -> ft
      when :area, :material_area then qty_raw / 144.0     # in² -> ft²
      when :volume               then qty_raw / 1728.0    # in³ -> ft³
      else qty_raw
      end
    end

    # -------- IDs
    def uid
      "li_" + (Time.now.to_f * 1000).to_i.to_s(36) + "_" + rand(36**6).to_s(36)
    end

    def pid(entity)
      entity.respond_to?(:persistent_id) ? entity.persistent_id : entity.object_id
    end
  end
  
  # ------------------------------
  # Model-level registry: item_id -> [persistent_ids]
  # ------------------------------
  module Registry
    module_function

    def read_index(model)
      raw = model.get_attribute(MDKEY, 'index_json')
      return {} unless raw.is_a?(String) && !raw.empty?
      JSON.parse(raw)
    rescue JSON::ParserError
      {}
    end

    def write_index(model, hash)
      model.set_attribute(MDKEY, 'index_json', JSON.generate(hash))
    end

    def add_link(model, item_id, pid)
      idx = read_index(model)
      arr = idx[item_id] || []
      unless arr.include?(pid)
        arr << pid
        idx[item_id] = arr
        write_index(model, idx)
      end
    end

    def remove_link(model, item_id, pid)
      idx = read_index(model)
      return unless idx[item_id]
      idx[item_id].delete(pid)
      idx.delete(item_id) if idx[item_id].empty?
      write_index(model, idx)
    end

    def pids_for_item(model, item_id)
      (read_index(model)[item_id] || []).dup
    end

    def all_items(model)
      seen = {}
      Util.each_entity_with_xform(model) do |ent, _|
        Util.items_for(ent).each do |it|
          iid = it[:item_id]
          next unless iid
          seen[iid] ||= it
        end
      end
      seen
    end

    def build_index(model)
        idx = {}
        Util.each_entity_with_xform(model) do |ent, _|
            pid = Util.pid(ent)
            Util.items_for(ent).each do |it|
                iid = it[:item_id]
                next unless iid
                (idx[iid] ||= []) << pid   
            end
        end
        idx
    end

    def ensure_index(model)
        current = read_index(model)
        fresh   = build_index(model)
        return false if current == fresh  # no-op – avoid noisy writes
        write_index(model, fresh)
        true
    end

    def update_item_fields(model, item_id, new_fields)
      # Update assignments on all linked entities
      pids_for_item(model, item_id).each do |pid|
        ent = model.find_entity_by_persistent_id(pid) rescue nil
        next unless ent&.valid?
        items = Util.items_for(ent)
        changed = false
        items.map! do |it|
          if it[:item_id] == item_id
            changed = true
            ms = (new_fields[:measure] || it[:measure] || :count).to_sym
            it.merge(new_fields).merge(unit: Util.unit_for(ms))
          else
            it
          end
        end
        Util.set_items(ent, items) if changed
      end

      # Upsert catalog definition to keep it authoritative
      base = Catalog.get(model, item_id) || all_items(model)[item_id] || {}
      merged = base.merge(new_fields).merge(item_id: item_id)
      ms = (merged[:measure] || :count).to_sym
      Catalog.upsert(model, merged.merge(unit: Util.unit_for(ms)))
    end

    def delete_everywhere(item_id)
        model = Sketchup.active_model
        model.start_operation('Delete Takeoff', true)
        Registry.delete_item_everywhere(model, item_id)
        Catalog.delete(model, item_id)  # <-- add this line
        model.commit_operation
        AutoIndex.rebuild!(model)
        @dlg.execute_script("window.Takeoff.onDeleted()")
    end

    def delete_item_everywhere(model, item_id)
      iid = item_id.to_s
      removed = 0

      # Sweep entities depth-first
      TakeoffMVP::Util.each_entity_with_xform(model) do |ent, _|
        next unless ent&.valid?
        arr = TakeoffMVP::Util.items_for(ent)
        next if arr.empty?
        before = arr.length
        arr.reject! { |it| it[:item_id].to_s == iid }
        if arr.length != before
          TakeoffMVP::Util.set_items(ent, arr)
          removed += (before - arr.length)
        end
      end

      # Safety: some users (or old versions) attach on definitions; clean those too
      model.definitions.each do |defn|
        next unless defn&.valid?
        dict = defn.attribute_dictionary(TakeoffMVP::DKEY, false)
        next unless dict
        raw = dict['items_json']
        next unless raw.is_a?(String) && !raw.empty?
        items = JSON.parse(raw, symbolize_names: true) rescue []
        next if items.empty?
        before = items.length
        items.reject! { |it| it[:item_id].to_s == iid }
        if items.length != before
          defn.attribute_dictionary(TakeoffMVP::DKEY, true)['items_json'] = JSON.generate(items)
          removed += (before - items.length)
        end
      end

      # Drop from index
      idx = read_index(model)
      idx.delete(iid)
      write_index(model, idx)

      removed
    end
end


  # ------------------------------
  # Model-level catalog of item definitions
  # ------------------------------
  module Catalog
    module_function

    KEY     = 'items_defs_json'.freeze
    VER_KEY = 'catalog_version'.freeze
    VERSION = 1

    # REPLACE: return catalog with STRING item_ids as keys
    def read(model)
      raw = model.get_attribute(MDKEY, KEY)
      return {} unless raw.is_a?(String) && !raw.empty?

      parsed = JSON.parse(raw, symbolize_names: true)
      out = {}
      parsed.each do |k, it|
        iid = k.to_s
        ms  = (it[:measure] || :count).to_sym
        out[iid] = {
          item_id: iid,
          name:    (it[:name]  || '').to_s,
          code:    (it[:code]  || '').to_s,
          measure: ms,
          factor:  (it[:factor] || 1).to_f,
          unit:    Util.unit_for(ms),
          notes:   (it[:notes] || '').to_s
        }
      end
      out
    rescue JSON::ParserError
      {}
    end

    # REPLACE: always look up with string key
    def get(model, item_id)
      read(model)[item_id.to_s]
    end


    def write(model, hash)
      model.set_attribute(MDKEY, KEY, JSON.generate(hash))
      model.set_attribute(MDKEY, VER_KEY, VERSION)
    end

    def upsert(model, item)
      return unless item && item[:item_id]
      ms = (item[:measure] || :count).to_sym
      norm = {
        item_id: item[:item_id].to_s,
        name:    (item[:name] || '').to_s,
        code:    (item[:code] || '').to_s,
        measure: ms,
        factor:  item[:factor].to_f,
        unit:    Util.unit_for(ms),
        notes:   (item[:notes] || '').to_s
      }
      h = read(model)
      h[norm[:item_id]] = norm
      write(model, h)
      norm
    end

    # in TakeoffMVP::Catalog
    def delete(model, item_id)
        h = read(model)
        h.delete(item_id.to_s)   # <-- ensure string key
        write(model, h)
    end

    # One-time seed for older models: derive catalog from any entity assignments.
    def migrate_if_needed(model)
      h   = read(model)
      ver = model.get_attribute(MDKEY, VER_KEY)
      return if ver && !h.empty?
      seeded = false
      Util.each_entity_with_xform(model) do |ent, _|
        Util.items_for(ent).each do |it|
          next unless it[:item_id]
          unless h.key?(it[:item_id])
            ms = (it[:measure] || :count).to_sym
            h[it[:item_id]] = {
              item_id: it[:item_id],
              name:    (it[:name]  || '').to_s,
              code:    (it[:code]  || '').to_s,
              measure: ms,
              factor:  it[:factor].to_f,
              unit:    Util.unit_for(ms),
              notes:   (it[:notes] || '').to_s
            }
            seeded = true
          end
        end
      end
      if seeded || !ver
        write(model, h)
      end
    end
  end


  # ------------------------------
  # Auto index rebuilder (Option C) + UI refresh
  # ------------------------------
  module AutoIndex
    @busy = false
    module_function
    def rebuild!(model)
      return unless model&.valid?
      return if @busy
      @busy = true
      begin
        # Append to the last user op; don't pollute Undo.
        model.start_operation('Takeoff: Rebuild Index', true, false, true) # transparent
        Registry.ensure_index(model)
        model.commit_operation
        # Refresh any open panels shortly after commit
        UI.start_timer(0.05, false) do
          begin
            TakeoffMVP::Inspector.refresh
            TakeoffMVP::Editor.refresh_if_open
          rescue
          end
        end
      ensure
        @busy = false
      end
    end
  end

  class ModelObs < Sketchup::ModelObserver
    def onTransactionCommit(model); AutoIndex.rebuild!(model); end
    def onTransactionUndo(model);    AutoIndex.rebuild!(model); end
    def onTransactionRedo(model);    AutoIndex.rebuild!(model); end
  end

  class AppObs < Sketchup::AppObserver
    def onNewModel(model)  ; TakeoffMVP.attach_model_once(model); end  
    def onOpenModel(model) ; TakeoffMVP.attach_model_once(model); end
  end

  # ------------------------------
  # Quantifiers (transform-aware)
  # ------------------------------
  module Quant
    module_function

    def area(entity, xform:, material: nil)
      case entity
      when Sketchup::Face
        Util.face_area(entity, xform, only_material: material)
      when Sketchup::Group, Sketchup::ComponentInstance
        sum = 0.0
        xf  = xform * entity.transformation
        entity.definition.entities.grep(Sketchup::Face) { |f| sum += Util.face_area(f, xf, only_material: material) }
        sum
      when Sketchup::Model
        sum = 0.0
        entity.entities.grep(Sketchup::Face) { |f| sum += Util.face_area(f, xform, only_material: material) }
        sum
      else
        0.0
      end
    end

    def length(entity, xform:, material: nil)
      case entity
      when Sketchup::Edge
        Util.edge_length(entity, xform, only_material: material)
      when Sketchup::Group, Sketchup::ComponentInstance
        sum = 0.0
        xf  = xform * entity.transformation
        entity.definition.entities.grep(Sketchup::Edge) { |e| sum += Util.edge_length(e, xf, only_material: material) }
        sum
      when Sketchup::Model
        sum = 0.0
        entity.entities.grep(Sketchup::Edge) { |e| sum += Util.edge_length(e, xform, only_material: material) }
        sum
      else
        0.0
      end
    end

    def volume(entity, xform:)
      case entity
      when Sketchup::Group, Sketchup::ComponentInstance
        v = Util.entity_volume(entity) # includes instance scaling
        return v if v > 0.0
        sum = 0.0
        entity.definition.entities.each do |e|
          next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
          sum += Util.entity_volume(e)
        end
        sum
      when Sketchup::Model
        sum = 0.0
        entity.entities.each do |e|
          next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
          sum += Util.entity_volume(e)
        end
        sum
      else
        0.0
      end
    end

    def count(_entity) = 1.0
  end

  # ------------------------------
  # Aggregation & totals
  # ------------------------------
  class Aggregator
    Result = Struct.new(:item_id, :code, :name, :measure, :unit, :qty, :notes, keyword_init: true)
    def initialize
      @rows = Hash.new { |h,k| h[k] = 0.0 }
      @meta = {}
    end
    def add_row(key, qty, meta)
      @rows[key] += qty
      @meta[key] = meta
    end
    def rows
      @rows.map { |k, qty|
        meta = @meta[k]
        Result.new(**meta.merge(qty: qty))
      }
    end
  end

  module Compute
    module_function
    def totals(model)
      aggr  = Aggregator.new
      Util.each_entity_with_xform(model, Geom::Transformation.new) do |ent, xf|
        next unless ent.valid?
        Util.items_for(ent).each do |item|
          measure = item[:measure].to_sym
          raw =
            case measure
            when :area         then Quant.area(ent, xform: xf, material: nil)
            when :material_area
              Quant.area(ent, xform: xf, material: item[:notes].to_s)
            when :length       then Quant.length(ent, xform: xf, material: nil)
            when :volume       then Quant.volume(ent, xform: xf)
            when :count        then Quant.count(ent)
            else 0.0
            end
          qty  = Util.to_unit(raw, measure) * item[:factor].to_f
          unit = Util.unit_for(measure)
          key = [item[:item_id], item[:code], item[:name], measure, unit, item[:notes]]
          aggr.add_row(key, qty, {
            item_id: item[:item_id], code: item[:code], name: item[:name],
            measure: measure, unit: unit, notes: item[:notes]
          })
        end
      end
      aggr.rows
    end

        # Sum quantities grouped strictly by item_id (independent of name/code drift).
    def totals_by_item_id(model)
      sums = Hash.new(0.0)
      Util.each_entity_with_xform(model, Geom::Transformation.new) do |ent, xf|
        next unless ent&.valid?
        Util.items_for(ent).each do |item|
          iid = item[:item_id]
          next unless iid
          measure = (item[:measure] || :count).to_sym
          raw =
            case measure
            when :area          then Quant.area(ent, xform: xf, material: nil)
            when :material_area then Quant.area(ent, xform: xf, material: item[:notes].to_s)
            when :length        then Quant.length(ent, xform: xf, material: nil)
            when :volume        then Quant.volume(ent, xform: xf)
            when :count         then Quant.count(ent)
            else 0.0
            end
          qty = Util.to_unit(raw, measure) * item[:factor].to_f
          sums[iid] += qty
        end
      end
      sums
    end

    # Build rows for UI/CSV from the catalog (authoritative) + computed sums (qty).
    def rows_for_catalog(model)
      cat  = Catalog.read(model)                 # { item_id => def }
      sums = totals_by_item_id(model)            # { item_id => qty }
      # Include items that exist on entities but aren't in catalog (paranoia/back-compat).
      fallback_defs = Registry.all_items(model)  # { item_id => any_seen_item_hash }

      ids = (cat.keys + sums.keys + fallback_defs.keys).uniq
      ids.map do |iid|
        defn = cat[iid] || fallback_defs[iid] || { item_id: iid, name: '', code: '', measure: :count, factor: 1.0, notes: '' }
        ms   = (defn[:measure] || :count).to_sym
        unit = Util.unit_for(ms)
        Aggregator::Result.new(
          item_id: iid,
          code:    defn[:code].to_s,
          name:    defn[:name].to_s,
          measure: ms,
          unit:    unit,
          qty:     (sums[iid] || 0.0),
          notes:   defn[:notes].to_s
        )
      end
    end

  end

  # ------------------------------
  # Unified Inspector (List + Inline Editor)
  # ------------------------------
  module Inspector
    module_function

    def open
      @dlg&.close
      @dlg = UI::HtmlDialog.new({
        dialog_title: 'Takeoff',
        width: 760, height: 600, resizable: true,
        style: UI::HtmlDialog::STYLE_DIALOG
      })

      # JS -> Ruby callbacks
      @dlg.add_action_callback('panel_ready'){ |_d,_| refresh }
      @dlg.add_action_callback('openEditor'){ |_d, item_id| load_item_fields(item_id.to_s) }
      @dlg.add_action_callback('newItem'){ |_d,_| @dlg.execute_script("window.Takeoff.clearForm()") }
      @dlg.add_action_callback('save'){ |_d, json| save_from_form(json) }
      @dlg.add_action_callback('select'){ |_d, iid| select_entities(iid.to_s) }
      @dlg.add_action_callback('assign'){ |_d, iid| assign_to_selection(iid.to_s) }
      @dlg.add_action_callback('remove'){ |_d, iid| remove_from_selection(iid.to_s) }
      @dlg.add_action_callback('delete'){ |_d, iid| delete_everywhere(iid.to_s) }

      @dlg.set_html(html)
      @dlg.center
      @dlg.show
    end

    def refresh
      return unless @dlg
      model = Sketchup.active_model
      rows  = Compute.rows_for_catalog(model)
      payload = rows.map { |r|
        { item_id: r.item_id, name: r.name, code: r.code,
          measure: r.measure.to_s, unit: r.unit, qty: r.qty, notes: r.notes }
      }
      @dlg.execute_script("window.Takeoff.loadList(#{JSON.generate(payload)})")
    rescue
      # ignore if dialog closed
    end

    def load_item_fields(item_id)
      return unless @dlg
      model = Sketchup.active_model
      it = Catalog.get(model, item_id) || Registry.all_items(model)[item_id]
      unless it
        @dlg.execute_script("window.Takeoff.onMissing()")
        return
      end
      ms = (it[:measure] || :count).to_sym
      it = it.merge(unit: Util.unit_for(ms))
      @dlg.execute_script("window.Takeoff.loadForm(#{JSON.generate(it)})")
    end

    # ---- Actions (mirror Editor logic but target this dialog)
    def save_from_form(json)
      h = JSON.parse(json, symbolize_names: true)
      model = Sketchup.active_model
      ms = h[:measure].to_s.downcase.to_sym

      model.start_operation('Save Takeoff', true)
      if h[:item_id].to_s.strip.empty?
        # Create new item (catalog always; attach if selection not empty)
        item_id = Util.uid
        item = {
          item_id: item_id,
          name:    h[:name].to_s,
          code:    h[:code].to_s,
          measure: ms,
          factor:  h[:factor].to_f,
          unit:    Util.unit_for(ms),
          notes:   h[:notes].to_s
        }
        Catalog.upsert(model, item)
        sel = model.selection
        unless sel.empty?
          sel.each do |e|
            Util.add_item(e, item)
            Registry.add_link(model, item_id, Util.pid(e))
          end
        end
        model.commit_operation
        AutoIndex.rebuild!(model)
        @dlg.execute_script("window.Takeoff.onSaved('#{item_id}')")
      else
        item_id = h[:item_id].to_s
        # Update entities + catalog
        Registry.update_item_fields(model, item_id, {
          name:    h[:name].to_s, code: h[:code].to_s,
          measure: ms, factor: h[:factor].to_f,
          unit:    Util.unit_for(ms), notes: h[:notes].to_s
        })
        Catalog.upsert(model, {
          item_id: item_id, name: h[:name].to_s, code: h[:code].to_s,
          measure: ms, factor: h[:factor].to_f, unit: Util.unit_for(ms), notes: h[:notes].to_s
        })
        model.commit_operation
        AutoIndex.rebuild!(model)
        @dlg.execute_script("window.Takeoff.onSaved('#{item_id}')")
      end
    rescue => e
      UI.messagebox("Save failed: #{e.message}")
    end

    def select_entities(item_id)
      model = Sketchup.active_model
      pids = Registry.pids_for_item(model, item_id)
      ents = pids.map { |pid| model.find_entity_by_persistent_id(pid) rescue nil }.compact.select(&:valid?)
      sel = model.selection; sel.clear; ents.each { |e| sel.add(e) }
    end

    def assign_to_selection(item_id)
      model = Sketchup.active_model
      it = Catalog.get(model, item_id) || Registry.all_items(model)[item_id]
      return unless it
      ms = (it[:measure] || :count).to_sym
      norm = it.merge(unit: Util.unit_for(ms))
      sel = model.selection
      return if sel.empty?
      model.start_operation('Assign To Selection', true)
      sel.each do |e|
        arr = Util.items_for(e)
        unless arr.any? { |row| row[:item_id] == item_id }
          Util.add_item(e, norm)
          Registry.add_link(model, item_id, Util.pid(e))
        end
      end
      model.commit_operation
      AutoIndex.rebuild!(model)
    end

    def remove_from_selection(item_id)
      model = Sketchup.active_model
      sel = model.selection
      return if sel.empty?
      model.start_operation('Remove From Selection', true)
      sel.each do |e|
        before = Util.items_for(e).length
        Util.remove_item_from_entity(e, item_id)
        after  = Util.items_for(e).length
        if before != after
          Registry.remove_link(model, item_id, Util.pid(e))
        end
      end
      model.commit_operation
      AutoIndex.rebuild!(model)
    end

    # in TakeoffMVP::Inspector
        def delete_everywhere(item_id)
            model = Sketchup.active_model
            model.start_operation('Delete Takeoff', true)
            Registry.delete_item_everywhere(model, item_id)
            Catalog.delete(model, item_id)  # <-- add this line
            model.commit_operation
            AutoIndex.rebuild!(model)
            @dlg.execute_script("window.Takeoff.onDeleted()")
        end


    def html
      <<~HTML
      <!doctype html>
      <html>
      <head>
        <meta charset="utf-8" />
        <title>Takeoff</title>
        <style>
          * { box-sizing:border-box; font-family:-apple-system, Segoe UI, Roboto, sans-serif; }
          body { margin:0; padding:12px; background:#f8f9fb; color:#111; }
          input, select, button { padding:8px; border:1px solid #d0d7de; border-radius:8px; }
          button { cursor:pointer; }
          .top { display:grid; gap:8px; margin-bottom:8px; }
          .form-row {
            display:grid;
            grid-template-columns: 1.4fr 0.9fr 0.9fr 0.7fr 1.6fr; /* name, code, measure, factor, notes */
            gap:8px;
            align-items:center;
          }
          .form-buttons {
            display:grid; gap:8px; grid-template-columns: repeat(5, minmax(120px, 1fr));
          }
          .muted { color:#6b7280; font-size:12px; }
          .list { background:#fff; border:1px solid #e5e7eb; border-radius:12px; height: calc(100vh - 210px); overflow:auto; }
          .row { display:grid; grid-template-columns: 1fr 120px; gap:8px; padding:10px 12px; align-items:center; }
          .row + .row { border-top:1px solid #eef0f3; }
          .row:hover { background:#f3f4f6; }
          .name { font-weight:600; }
          .meta { color:#6b7280; font-size:12px; }
          .qty { text-align:right; font-variant-numeric:tabular-nums; }
          .searchbar { display:flex; gap:8px; }
          .statusbar { margin-top:6px; min-height:1em; }
          .unitpill { display:inline-block; padding:2px 6px; border:1px solid #e5e7eb; border-radius:999px; font-size:12px; }
          .danger { border-color:#ef4444; color:#b91c1c; }
          .primary { background:#111; color:#fff; border-color:#111; }
          .primary:disabled { background:#9ca3af; border-color:#9ca3af; }
        </style>
      </head>
      <body>
        <div class="top">
          <!-- Inline editor row -->
          <div class="form-row">
            <input id="f_name" placeholder="Name">
            <input id="f_code" placeholder="Code">
            <select id="f_measure">
              <option>area</option><option>length</option><option>volume</option><option>count</option><option>material_area</option>
            </select>
            <input id="f_factor" placeholder="1.0" value="1.0">
            <input id="f_notes" placeholder="Notes">
          </div>
          <div class="searchbar">
            <span class="muted">Unit: <span id="unitpill" class="unitpill">sf</span></span>
            <input id="search" placeholder="Search name / code / measure…" style="flex:1;">
            <button id="btn_new">New</button>
          </div>
          <div class="form-buttons">
            <button id="btn_save" class="primary" disabled>Save</button>
            <button id="btn_assign">Assign to Current Selection</button>
            <button id="btn_remove">Remove from Current Selection</button>
            <button id="btn_select">Select in Model</button>
            <button id="btn_delete" class="danger">Delete Everywhere</button>
          </div>
          <div class="statusbar muted" id="status"></div>
        </div>

        <div class="list" id="list"></div>

        <script>
          const el = id => document.getElementById(id);
          const UNIT_FOR = { area:'sf', material_area:'sf', length:'lf', volume:'cf', count:'ea' };
          const fmt = q => (Math.round(q*1000)/1000).toString();

          let rows = [];
          let current = '';   // item_id or ''
          let dirty = false;

          function skp(action, payload){
            if (window.sketchup && window.sketchup[action]) { window.sketchup[action](payload); }
          }

          function setUnit(measure){
            el('unitpill').textContent = (UNIT_FOR[measure] || 'ea');
          }
          function setDirty(v){
            dirty = !!v;
            el('btn_save').disabled = !(dirty && el('f_name').value.trim().length > 0);
          }
          function clearForm(){
            current = '';
            ['f_name','f_code','f_notes'].forEach(id=> el(id).value = '');
            el('f_measure').value = 'area';
            el('f_factor').value = '1.0';
            setUnit('area');
            setDirty(false);
            el('status').textContent = 'New item';
          }

          function loadForm(it){
            current = it.item_id || '';
            el('f_name').value    = it.name || '';
            el('f_code').value    = it.code || '';
            el('f_measure').value = (it.measure || 'area');
            el('f_factor').value  = (it.factor != null ? it.factor : 1.0);
            el('f_notes').value   = it.notes || '';
            setUnit(el('f_measure').value);
            setDirty(false);
            el('status').textContent = current ? `Editing ${current}` : 'New item';
          }
          function onMissing(){ el('status').textContent = 'Item not found.'; }
          function onDeleted(){ clearForm(); }

          function onSaved(item_id){
            current = item_id;
            el('status').textContent = 'Saved ✓';
            setTimeout(()=>{ if (el('status').textContent === 'Saved ✓') el('status').textContent=''; }, 1200);
          }

          function renderList(){
            const q = el('search').value.toLowerCase();
            const list = el('list'); list.innerHTML = '';
            rows
              .filter(r => (r.name+' '+(r.code||'')+' '+r.measure).toLowerCase().includes(q))
              .sort((a,b)=> a.name.localeCompare(b.name))
              .forEach(r=>{
                const div = document.createElement('div');
                div.className = 'row';
                div.innerHTML = `
                  <div>
                    <div class="name">${r.name || '—'}</div>
                    <div class="meta">${r.code || '—'} • ${r.measure}</div>
                  </div>
                  <div class="qty">${fmt(r.qty)} ${r.unit}</div>
                `;
                div.onclick = () => skp('openEditor', r.item_id);
                list.appendChild(div);
              });
            if (!list.children.length) {
              const blank = document.createElement('div');
              blank.className = 'row';
              blank.innerHTML = `<div class="meta">No takeoffs yet. Use the form above to add one.</div><div></div>`;
              list.appendChild(blank);
            }
          }

          function loadList(arr){ rows = Array.isArray(arr)?arr:[]; renderList(); }

          // Wire inputs -> dirty & unit
          ['f_name','f_code','f_notes','f_factor'].forEach(id=>{
            el(id).addEventListener('input', ()=> setDirty(true));
          });
          el('f_measure').addEventListener('change', ()=>{ setUnit(el('f_measure').value); setDirty(true); });

          // Buttons
          el('btn_new').onclick = ()=> skp('newItem');
          el('btn_save').onclick = ()=>{
            const m = el('f_measure').value;
            const payload = {
              item_id: current,
              name:    el('f_name').value,
              code:    el('f_code').value,
              measure: m,
              factor:  parseFloat(el('f_factor').value || '1'),
              unit:    UNIT_FOR[m],
              notes:   el('f_notes').value
            };
            skp('save', JSON.stringify(payload));
            setDirty(false);
          };
          el('btn_assign').onclick = ()=> current && skp('assign', current);
          el('btn_remove').onclick = ()=> current && skp('remove', current);
          el('btn_select').onclick = ()=> current && skp('select', current);
          el('btn_delete').onclick = ()=> current && skp('delete', current);

          // Search
          el('search').addEventListener('input', renderList);

          // Keyboard: Enter = Save; Esc = New
          document.addEventListener('keydown', (ev)=>{
            if (ev.key === 'Enter' && (document.activeElement.tagName === 'INPUT' || document.activeElement.tagName === 'SELECT')) {
              if (!el('btn_save').disabled) el('btn_save').click();
            } else if (ev.key === 'Escape') {
              el('btn_new').click();
            }
          });

          // Expose to Ruby
          window.Takeoff = { loadList, loadForm, clearForm, onMissing, onDeleted, onSaved };

          // ready handshake
          document.addEventListener('DOMContentLoaded', ()=> { if (window.sketchup && window.sketchup.panel_ready) window.sketchup.panel_ready(''); });
        </script>
      </body>
      </html>
      HTML
    end
  end


  module Editor
    module_function

    def open(item_id)
      @dlg&.close
      @dlg = UI::HtmlDialog.new({
        dialog_title: (item_id ? 'Edit Takeoff' : 'New Takeoff'),
        width: 560, height: 520, resizable: true,
        style: UI::HtmlDialog::STYLE_DIALOG
      })
      @dlg.add_action_callback('panel_ready'){ |_d,_| load(item_id) }
      @dlg.add_action_callback('save'){ |_d, json| save(json) }
      @dlg.add_action_callback('select'){ |_d, iid| select_entities(iid.to_s) }
      @dlg.add_action_callback('assign'){ |_d, iid| assign_to_selection(iid.to_s) }
      @dlg.add_action_callback('remove'){ |_d, iid| remove_from_selection(iid.to_s) }
      @dlg.add_action_callback('delete'){ |_d, iid| delete_everywhere(iid.to_s) }
      @dlg.set_html(html)
      @dlg.center
      @dlg.show
    end

    def refresh_if_open
      return unless @dlg
      # Re-load current item to update qty preview (if still exists)
      @dlg.execute_script("window.Takeoff.refreshFromSketchUp()")
    rescue
    end

    def load(item_id)
      model = Sketchup.active_model
      if item_id && !item_id.empty?
        it = Catalog.get(model, item_id) || Registry.all_items(model)[item_id]
        unless it
          @dlg.execute_script("window.Takeoff.onMissing()")
          return
        end
        ms = (it[:measure] || :count).to_sym
        it = it.merge(unit: Util.unit_for(ms))
        send_payload(it)
      else
        # new item template
        send_payload({ item_id: '', name: '', code: '', measure: 'area', unit: 'sf', factor: 1.0, notes: '' })
      end
    end


    def send_payload(it)
      @dlg.execute_script("window.Takeoff.loadForm(#{JSON.generate(it)})")
    end

    def selection_totals(item)
      # compute qty for preview (using the item fields) over the whole model
      rows = Compute.totals(Sketchup.active_model)
      row = rows.find{ |r| r.name == item[:name] && r.measure.to_s == item[:measure].to_s && r.code.to_s == item[:code].to_s }
      row ? row.qty : nil
    end

    # ---- Actions
    def save(json)
      h = JSON.parse(json, symbolize_names: true)
      model = Sketchup.active_model
      ms = h[:measure].to_s.downcase.to_sym

      model.start_operation('Save Takeoff', true)
      if h[:item_id].to_s.strip.empty?
        # create new id and optionally assign to selection
        item_id = Util.uid
        item = {
          item_id: item_id,
          name:    h[:name].to_s,
          code:    h[:code].to_s,
          measure: ms,
          factor:  h[:factor].to_f,
          unit:    Util.unit_for(ms),
          notes:   h[:notes].to_s
        }

        # Always persist definition in the catalog
        Catalog.upsert(model, item)

        sel = model.selection
        if sel.empty?
          # No attachments; index remains purely derived (no link to write)
        else
          sel.each do |e|
            Util.add_item(e, item)
            Registry.add_link(model, item_id, Util.pid(e))
          end
        end
        model.commit_operation
        AutoIndex.rebuild!(model)
        @dlg.execute_script("window.Takeoff.onSaved('#{item_id}')")
      else
        item_id = h[:item_id].to_s

        # Update entities + index
        Registry.update_item_fields(model, item_id, {
          name:    h[:name].to_s,
          code:    h[:code].to_s,
          measure: ms,
          factor:  h[:factor].to_f,
          unit:    Util.unit_for(ms),
          notes:   h[:notes].to_s
        })

        # Ensure catalog is updated as well (authoritative)
        Catalog.upsert(model, {
          item_id: item_id,
          name:    h[:name].to_s,
          code:    h[:code].to_s,
          measure: ms,
          factor:  h[:factor].to_f,
          unit:    Util.unit_for(ms),
          notes:   h[:notes].to_s
        })

        model.commit_operation
        AutoIndex.rebuild!(model)
        @dlg.execute_script("window.Takeoff.onSaved('#{item_id}')")
      end
    end


    def select_entities(item_id)
      model = Sketchup.active_model
      pids = Registry.pids_for_item(model, item_id)
      ents = pids.map { |pid| model.find_entity_by_persistent_id(pid) rescue nil }.compact.select(&:valid?)
      sel = model.selection; sel.clear; ents.each { |e| sel.add(e) }
    end

    def assign_to_selection(item_id)
      model = Sketchup.active_model
      it = Catalog.get(model, item_id) || Registry.all_items(model)[item_id]
      return unless it
      ms = (it[:measure] || :count).to_sym
      norm = it.merge(unit: Util.unit_for(ms))
      sel = model.selection
      return if sel.empty?
      model.start_operation('Assign To Selection', true)
      sel.each do |e|
        arr = Util.items_for(e)
        unless arr.any? { |row| row[:item_id] == item_id }
          Util.add_item(e, norm)
          Registry.add_link(model, item_id, Util.pid(e))
        end
      end
      model.commit_operation
      AutoIndex.rebuild!(model)
    end


    def remove_from_selection(item_id)
      model = Sketchup.active_model
      sel = model.selection
      return if sel.empty?
      model.start_operation('Remove From Selection', true)
      sel.each do |e|
        before = Util.items_for(e).length
        Util.remove_item_from_entity(e, item_id)
        after  = Util.items_for(e).length
        if before != after
          Registry.remove_link(model, item_id, Util.pid(e))
        end
      end
      model.commit_operation
      AutoIndex.rebuild!(model)
    end

    def delete_everywhere(item_id)
      return if item_id.to_s.empty?
      model = Sketchup.active_model
      model.start_operation('Delete Takeoff (Everywhere)', true)
      Registry.delete_item_everywhere(model, item_id)  # remove all assignments + index entry
      Catalog.delete(model, item_id)                   # remove catalog definition
      model.commit_operation
      AutoIndex.rebuild!(model)
      @dlg.execute_script("window.Takeoff.onDeleted()")
    end


    def html
      <<~HTML
      <!doctype html>
      <html>
      <head>
        <meta charset="utf-8" />
        <title>Takeoff Editor</title>
        <style>
        * { box-sizing:border-box; font-family:-apple-system, Segoe UI, Roboto, sans-serif; }
        body { margin:0; padding:12px; background:#f8f9fb; color:#111; }
        .grid { display:grid; grid-template-columns: 1fr 1fr; gap:12px; }
        input, select, button { padding:8px; border:1px solid #d0d7de; border-radius:8px; }
        button { cursor:pointer; }
        .row { display:flex; gap:8px; align-items:center; margin-top:10px; flex-wrap:wrap; }
        .muted { color:#6b7280; font-size:12px; }
        .spacer { height:6px; }

        /* Button layout (predictable) */
        .buttons { display: grid; gap: 8px; margin-top: 10px; }
        .buttons-3 { grid-template-columns: repeat(3, minmax(160px, 1fr)); }
        .buttons-2 { grid-template-columns: repeat(2, minmax(160px, 1fr)); }
        .buttons button { width: 100%; }

        /* Status bottom-left */
        .statusbar {
            margin-top: 8px;
            display: flex;
            justify-content: flex-start; /* left */
        }
        .statusbar .status {
            font-size: 12px;
            color: #6b7280;
            min-height: 1em;  /* prevents layout jump */
            white-space: nowrap;
        }
        /* Unified button grid: 3 equal columns, wraps as needed */
        .btn-grid {
        display: grid;
        grid-template-columns: repeat(3, 1fr);
        gap: 8px;
        margin-top: 10px;
        }

        /* Make all buttons look the same size and align text nicely */
        .btn-grid button {
        width: 100%;
        min-height: 44px;                 /* same vertical height */
        display: flex;                    /* center text vertically */
        align-items: center;
        justify-content: center;
        text-align: center;
        white-space: normal;              /* allow wrapping for long labels */
        line-height: 1.2;                 /* tidy two-line buttons */
        padding: 10px 12px;               /* consistent padding */
        }
        </style>

      </head>
      <body>
        <div style="margin-bottom:8px;">
          <label>Name<br><input id="f_name" placeholder="Name" style="width:100%;"></label>
        </div>

        <div class="grid">
          <div><label>Code<br><input id="f_code" placeholder="Code" style="width:100%;"></label></div>
          <div><label>Measure<br>
            <select id="f_measure" style="width:100%;">
              <option>area</option><option>length</option><option>volume</option><option>count</option><option>material_area</option>
            </select></label>
          </div>

          <div>
            <label>Unit<br>
              <select id="f_unit" disabled style="width:100%;"><option>sf</option></select>
            </label>
            <div class="muted">Unit is determined by Measure.</div>
          </div>

          <div><label>Factor<br><input id="f_factor" placeholder="1.0" value="1.0" style="width:100%;"></label></div>
          <div><label>Notes<br><input id="f_notes" placeholder="Notes" style="width:100%;"></label></div>
        </div>

        <div class="spacer"></div>

        <div class="btn-grid">
            <button id="btn_save"   disabled>Save</button>
            <button id="btn_select">Select in Model</button>
            <button id="btn_assign">Assign to Current Selection</button>
            <button id="btn_remove">Remove from Current Selection</button>
            <button id="btn_delete">Delete Everywhere</button>
        </div>

        <div class="statusbar">
            <span class="status" id="status"></span>
        </div>




        <script>
          const el = id => document.getElementById(id);
          const UNIT_FOR = { area:'sf', material_area:'sf', length:'lf', volume:'cf', count:'ea' };
          let current = null; // item_id or null for new
          let dirty = false;

          function skp(action, payload){
            if (window.sketchup && window.sketchup[action]) { window.sketchup[action](payload); }
          }
          function setUnit(measure){
            const u = UNIT_FOR[measure] || 'ea';
            el('f_unit').innerHTML = `<option>${u}</option>`;
            el('f_unit').value = u;
          }
          function setDirty(v){
            dirty = !!v;
            el('btn_save').disabled = !dirty;
          }
          function loadForm(it){
            current = it.item_id || '';
            el('f_name').value    = it.name || '';
            el('f_code').value    = it.code || '';
            el('f_measure').value = (it.measure || 'area');
            el('f_factor').value  = (it.factor != null ? it.factor : 1.0);
            el('f_notes').value   = it.notes || '';
            setUnit(el('f_measure').value);
            setDirty(false);
            el('status').textContent = current ? `Editing ${current}` : 'New takeoff';
          }
          function refreshFromSketchUp(){
            // noop; we rely on parent auto refresh; keep hook for future
          }
          function onMissing(){ el('status').textContent = 'Item not found.'; }
          function onDeleted(){ window.close(); }
          function onSaved(item_id){
            current = item_id;
            el('status').textContent = 'Saved ✓';
            setTimeout(()=>{ if (el('status').textContent === 'Saved ✓') el('status').textContent=''; }, 1500);
          }

          // Exposed to Ruby
          window.Takeoff = { loadForm, refreshFromSketchUp, onMissing, onDeleted, onSaved };

          // Wire inputs -> dirty
          ['f_name','f_code','f_measure','f_factor','f_notes'].forEach(id=>{
            const e = el(id);
            e.addEventListener(e.tagName==='SELECT' ? 'change' : 'input', ()=>{
              if (id==='f_measure') setUnit(e.value);
              setDirty(true);
            });
          });

          // Buttons
          el('btn_save').onclick = ()=>{
            const m = el('f_measure').value;
            const payload = {
              item_id: current,
              name:    el('f_name').value,
              code:    el('f_code').value,
              measure: m,
              factor:  parseFloat(el('f_factor').value || '1'),
              unit:    UNIT_FOR[m], // derived
              notes:   el('f_notes').value
            };
            skp('save', JSON.stringify(payload));
            setDirty(false);
          };
          el('btn_select').onclick = ()=> current && skp('select', current);
          el('btn_assign').onclick = ()=> current && skp('assign', current);
          el('btn_remove').onclick = ()=> current && skp('remove', current);
          el('btn_delete').onclick = ()=> current && skp('delete', current);

          // ready
          document.addEventListener('DOMContentLoaded', ()=> { if (window.sketchup && window.sketchup.panel_ready) window.sketchup.panel_ready(''); });
        </script>
      </body>
      </html>
      HTML
    end
  end

  # ------------------------------
  # CSV export via menu (unchanged behavior)
  # ------------------------------
  module Export
    HEADERS = %w[ItemID Code Name Measure Unit Quantity Notes].freeze
    module_function
    def to_csv(rows)
      CSV.generate do |csv|
        csv << HEADERS
        rows.each { |r| csv << [r.item_id, r.code, r.name, r.measure, r.unit, r.qty, r.notes] }
      end
    end
    def save_panel(default = 'takeoff.csv', rows:)
      path = UI.savepanel('Export CSV', '', default)
      return unless path
      File.write(path, to_csv(rows))
      UI.messagebox("Exported #{rows.size} rows to:\n#{path}")
    end
  end

  # ------------------------------
  # Commands & Registration
  # ------------------------------
  module Commands
    module_function

    def open_inspector
      Inspector.open
    end

    def export_csv
      rows = Compute.rows_for_catalog(Sketchup.active_model)
      Export.save_panel(rows: rows)
    end
  end

  unless @loaded
    @loaded = true
    require 'json'
    require 'csv'

    menu = UI.menu('Plugins').add_submenu(EXTENSION_NAME)
    menu.add_item('Open Takeoff Panel…') { Commands.open_inspector }
    menu.add_item('Export CSV…')         { Commands.export_csv }

    tb = UI::Toolbar.new(EXTENSION_NAME)
    tb.add_item(UI::Command.new('Panel'){ Commands.open_inspector })
    tb.add_item(UI::Command.new('Export'){ Commands.export_csv })
    tb.show

    # Observers
    @app_obs ||= AppObs.new
    Sketchup.add_observer(@app_obs)
    begin
        TakeoffMVP.attach_model_once(Sketchup.active_model) # handle late loads
    rescue
    end
  end
end
