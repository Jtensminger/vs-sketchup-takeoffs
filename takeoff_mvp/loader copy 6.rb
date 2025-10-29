# frozen_string_literal: true
# takeoff_mvp/loader.rb — plugin with HtmlDialog “Takeoff Panel” + locked Unit mapping
module TakeoffMVP
  EXTENSION_NAME = 'Takeoff MVP'.freeze
  DKEY           = 'Takeoff'.freeze        # per-entity attributes
  MDKEY          = 'Takeoff_Model'.freeze  # model-level attributes (index)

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

    # Accumulated transform walker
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
      when :length       then qty_raw / 12.0      # in -> ft
      when :area, :material_area then qty_raw / 144.0     # in² -> ft²
      when :volume       then qty_raw / 1728.0    # in³ -> ft³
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

    def ensure_index(model)
      idx = {}
      Util.each_entity_with_xform(model) do |ent, _|
        pid = Util.pid(ent)
        Util.items_for(ent).each do |it|
          iid = it[:item_id]
          next unless iid
          (idx[iid] ||= []) << pid
        end
      end
      write_index(model, idx)
    end

    def update_item_fields(model, item_id, new_fields)
      pids_for_item(model, item_id).each do |pid|
        ent = model.find_entity_by_persistent_id(pid) rescue nil
        next unless ent&.valid?
        items = Util.items_for(ent)
        changed = false
        items.map! do |it|
          if it[:item_id] == item_id
            changed = true
            # ENFORCE unit based on measure
            ms = (new_fields[:measure] || it[:measure]).to_sym
            it.merge(new_fields).merge(unit: Util.unit_for(ms))
          else
            it
          end
        end
        Util.set_items(ent, items) if changed
      end
    end

    def delete_item_everywhere(model, item_id)
      pids_for_item(model, item_id).each do |pid|
        ent = model.find_entity_by_persistent_id(pid) rescue nil
        next unless ent&.valid?
        Util.remove_item_from_entity(ent, item_id)
      end
      idx = read_index(model)
      idx.delete(item_id)
      write_index(model, idx)
    end
  end

    # ------------------------------
  # Auto index rebuilder (guarded)
  # ------------------------------
  module AutoIndex
    @busy = false
    module_function

    
    def rebuild!(model)
        return unless model&.valid?
        return if @busy
        @busy = true
        begin
            Registry.ensure_index(model)         # full rebuild of item_id -> pids

            # 🔄 NEW: refresh the HtmlDialog totals/list after rebuild (debounced)
            UI.start_timer(0.05, false) { TakeoffMVP::Panel.refresh rescue nil }
        ensure
            @busy = false
    end
end

  end

    # ------------------------------
  # Observers for Option C
  # ------------------------------
  class ModelObs < Sketchup::ModelObserver
    def onTransactionCommit(model)
      AutoIndex.rebuild!(model)
    end
    def onTransactionUndo(model)
      AutoIndex.rebuild!(model)
    end
    def onTransactionRedo(model)
      AutoIndex.rebuild!(model)
    end
  end


  class AppObs < Sketchup::AppObserver
    def onNewModel(model)
      attach(model)
    end
    def onOpenModel(model)
      attach(model)
    end

    private

    def attach(model)
      # Keep one model observer instance
      @model_obs ||= ModelObs.new
      model.add_observer(@model_obs)
      AutoIndex.rebuild!(model) # ensure fresh index on load
    end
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
  # Aggregation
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
      @rows.map do |k, qty|
        meta = @meta[k]
        Result.new(**meta.merge(qty: qty))
      end
    end
  end

  # ------------------------------
  # Export (CSV)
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
  # Core compute helpers for panel (uses ENFORCED unit)
  # ------------------------------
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
  end

  # ------------------------------
  # HtmlDialog Panel
  # ------------------------------
  module Panel
    module_function

    def open
      @dlg&.close
      @dlg = UI::HtmlDialog.new({
        dialog_title: 'Takeoff Panel',
        width: 720,
        height: 540,
        resizable: true,
        style: UI::HtmlDialog::STYLE_DIALOG
      })
      @dlg.add_action_callback('panel_ready') { |_d, _| refresh }
      @dlg.set_html(html)
      wire_callbacks(@dlg)
      @dlg.center
      @dlg.show
      refresh
    end

    def refresh
      model = Sketchup.active_model
      rows  = Compute.totals(model)
      payload = rows.map { |r|
        {
          item_id: r.item_id, name: r.name, code: r.code,
          measure: r.measure.to_s, unit: r.unit, qty: r.qty, notes: r.notes
        }
      }
      # Catalog of items (normalized measure/unit)
      all = Registry.all_items(model).transform_values { |it|
        ms = (it[:measure] || :count).to_sym
        it.merge(unit: Util.unit_for(ms)).transform_values { |v| v.is_a?(Symbol) ? v.to_s : v }
      }
      @dlg&.execute_script("window.Takeoff.loadData(#{JSON.generate(payload)}, #{JSON.generate(all)})")
    end

    def wire_callbacks(dlg)
      model = Sketchup.active_model

      dlg.add_action_callback('selectForItem') do |_d, item_id|
        pids = Registry.pids_for_item(model, item_id.to_s)
        ents = pids.map { |pid| model.find_entity_by_persistent_id(pid) rescue nil }.compact.select(&:valid?)
        sel = model.selection; sel.clear; ents.each { |e| sel.add(e) }
      end

      dlg.add_action_callback('saveItem') do |_d, json|
        h = JSON.parse(json, symbolize_names: true)
        # ENFORCE measure→unit server-side too
        ms = h[:measure].to_s.downcase.to_sym
        model.start_operation('Modify Line Item', true)
        Registry.update_item_fields(model, h[:item_id], {
          name: h[:name].to_s,
          measure: ms,
          factor: h[:factor].to_f,
          unit: Util.unit_for(ms),
          code: h[:code].to_s,
          notes: h[:notes].to_s
        })
        model.commit_operation
        refresh
      end

      dlg.add_action_callback('assignToSelection') do |_d, item_id|
        item_id = item_id.to_s
        it = Registry.all_items(model)[item_id]
        next UI.messagebox('Invalid item id') unless it
        # Normalize unit before attaching (in case legacy item stored odd unit)
        ms = (it[:measure] || :count).to_sym
        norm = it.merge(unit: Util.unit_for(ms))
        sel = model.selection
        next UI.messagebox('Select entities first.') if sel.empty?
        model.start_operation('Assign To Selection', true)
        sel.each do |e|
          arr = Util.items_for(e)
          unless arr.any? { |row| row[:item_id] == item_id }
            Util.add_item(e, norm)
            Registry.add_link(model, item_id, Util.pid(e))
          end
        end
        model.commit_operation
        refresh
      end

      dlg.add_action_callback('removeFromSelection') do |_d, item_id|
        item_id = item_id.to_s
        sel = model.selection
        next UI.messagebox('Select entities first.') if sel.empty?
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
        refresh
      end

      dlg.add_action_callback('deleteItem') do |_d, item_id|
        model.start_operation('Delete Line Item', true)
        Registry.delete_item_everywhere(model, item_id.to_s)
        model.commit_operation
        refresh
      end

      dlg.add_action_callback('createItem') do |_d, json|
        h  = JSON.parse(json, symbolize_names: true)
        ms = h[:measure].to_s.downcase.to_sym
        item_id = Util.uid
        item = {
          item_id: item_id,
          name:    h[:name].to_s,
          measure: ms,
          factor:  h[:factor].to_f,
          unit:    Util.unit_for(ms), # ENFORCED
          code:    h[:code].to_s,
          notes:   h[:notes].to_s
        }
        sel = model.selection
        model.start_operation('Create Line Item', true)
        if sel.empty?
          idx = Registry.read_index(model); idx[item_id] = []; Registry.write_index(model, idx)
        else
          sel.each do |e|
            Util.add_item(e, item)
            Registry.add_link(model, item_id, Util.pid(e))
          end
        end
        model.commit_operation
        refresh
      end

      dlg.add_action_callback('rebuildIndex') do |_d, _|
        Registry.ensure_index(model)
        refresh
      end
    end

    def html
      <<~HTML
      <!doctype html>
      <html>
      <head>
        <meta charset="utf-8" />
        <title>Takeoff Panel</title>
        <style>
          * { box-sizing: border-box; font-family: -apple-system, Segoe UI, Roboto, sans-serif; }
          body { margin: 0; padding: 12px; background:#f8f9fb; color:#111; }
          header { display:flex; gap:8px; align-items:center; margin-bottom:8px; }
          input, select, button, textarea { padding:8px; border:1px solid #d0d7de; border-radius:8px; }
          button { cursor:pointer; }
          .row { display:grid; grid-template-columns: 1fr 1fr; gap:12px; height: calc(100vh - 80px); }
          .card { background:#fff; border:1px solid #e5e7eb; border-radius:12px; padding:10px; overflow:auto; }
          .list { display:flex; flex-direction:column; gap:6px; }
          .item { display:grid; grid-template-columns: 1fr auto; gap:8px; padding:8px; border:1px solid #e5e7eb; border-radius:10px; }
          .meta { color:#555; font-size:12px; }
          .actions { display:flex; gap:6px; flex-wrap:wrap; }
          .grid2 { display:grid; grid-template-columns: 1fr 1fr; gap:8px; }
          .muted { color:#6b7280; }
          .inline { display:flex; gap:8px; align-items:center; }
          .readonly { opacity:0.6; }
          .card { padding: 12px; }
          .item { align-items: center; }
          .item.active { background: #f3f4f6; } /* subtle highlight */
          .qty { text-align: right; font-variant-numeric: tabular-nums; }
          .gap8 > * { margin-right: 8px; }
          .gap8 > *:last-child { margin-right: 0; }
        </style>
      </head>
      <body>
        <header>
          <input id="search" placeholder="Search name / code / measure…" style="flex:1">
          <button onclick="Takeoff.rebuildIndex()">Refresh</button>
        </header>
        <div class="row">
            <div class="card">
                <div class="actions gap8" style="margin-bottom:8px;">
                <input id="new_name"  placeholder="Name"  style="width:24%;">
                <select id="new_measure" style="width:18%;">
                    <option>area</option><option>length</option><option>volume</option><option>count</option><option>material_area</option>
                </select>
                <input id="new_factor" placeholder="1.0" value="1.0" style="width:10%;">
                <input id="new_code"   placeholder="Code"  style="width:16%;">
                <input id="new_notes"  placeholder="Notes" style="width:18%;">
                <button onclick="Takeoff.create()">Add & Assign</button>
            </div>
            <div class="list" id="list"></div>
          </div>
          <div class="card">
            <div class="grid2" style="margin-bottom:8px;">
                <div><label>Name<br><input id="f_name" placeholder="Name"></label></div>
                <div><label>Code<br><input id="f_code" placeholder="Code"></label></div>

                <div><label>Measure<br>
                    <select id="f_measure">
                    <option>area</option><option>length</option><option>volume</option><option>count</option><option>material_area</option>
                    </select></label>
                </div>



                <div><label>Factor<br><input id="f_factor" placeholder="1.0" value="1.0"></label></div>
                <div><label>Notes<br><input id="f_notes" placeholder="Notes"></label></div>
            </div>
            <div class="actions">
                <button id="btn_save" disabled>Save</button>
                <button onclick="Takeoff.select()">Select in Model</button>
                <button onclick="Takeoff.assign()">Assign to Current Selection</button>
            </div>
            <div class="actions" style="margin-top:6px;">
                <button onclick="Takeoff.remove()">Remove from Current Selection</button>
                <button onclick="Takeoff.delete()">Delete Everywhere</button>
                <span class="muted" id="status"></span>
            </div>

          </div>
        </div>

        <script>
          // Measure→Unit map (enforced in Ruby too)
          const UNIT_FOR = { area:'sf', material_area:'sf', length:'lf', volume:'cf', count:'ea' };
          let dirty = false;
          function setDirty(v=true){
            dirty = v;
            const b = document.getElementById('btn_save');
            if (b) b.disabled = !dirty;
          }


          window.Takeoff = (function(){
            let items = [];   // [{ item_id, name, code, measure, unit, qty, notes }]
            let catalog = {}; // item_id -> latest item fields
            let current = null;

            function el(id){ return document.getElementById(id); }
            function fmtQty(q){ return (Math.round(q*1000)/1000).toString(); }

            function setUnitSelect(selectEl, measure){
              const u = UNIT_FOR[measure] || 'ea';
              selectEl.innerHTML = `<option>${u}</option>`;
              selectEl.value = u;
            }

            function render(){
              const q = el('search').value.toLowerCase();
              const list = el('list'); list.innerHTML = '';
              items
                .filter(it => (it.name+' '+it.code+' '+it.measure+' '+it.unit).toLowerCase().includes(q))
                .sort((a,b)=> a.name.localeCompare(b.name))
                .forEach(it=>{
                  const div = document.createElement('div');
                  div.className = 'item';
                div.innerHTML = `
                    <div>
                        <strong>${it.name}</strong>
                        <span class="meta"> · ${it.code || '—'} · ${it.measure}</span>
                    </div>
                    <div class="actions">
                        <span class="qty" style="min-width:90px;">${fmtQty(it.qty)} ${it.unit}</span>
                        <button data-id="${it.item_id}" class="btn-edit">Edit</button>
                        <button data-id="${it.item_id}" class="btn-sel">Select</button>
                    </div>`;
                  list.appendChild(div);
                });
              list.querySelectorAll('.btn-edit').forEach(b => b.onclick = () => loadForm(b.dataset.id));
              list.querySelectorAll('.btn-sel').forEach(b => b.onclick  = () => skp('selectForItem', b.dataset.id));
              if (current && it.item_id === current) div.classList.add('active');
            }

            function loadForm(item_id){
              current = item_id;
              const it = (catalog[item_id] || {});
              el('f_name').value    = it.name    || '';
              el('f_measure').value = (it.measure || 'area');
              el('f_factor').value  = (it.factor  != null ? it.factor : 1.0);
              el('f_code').value    = it.code    || '';
              el('f_notes').value   = it.notes   || '';
              setUnitSelect(el('f_unit'), el('f_measure').value);
              el('status').textContent = `Editing ${item_id}`;
              setDirty(false);
            }

            function onMeasureChange(){
              setUnitSelect(el('f_unit'), el('f_measure').value);
            }

            function save(){
              if(!current) return;
              const m = el('f_measure').value;
              const payload = {
                item_id: current,
                name:    el('f_name').value,
                measure: m,
                factor:  parseFloat(el('f_factor').value || '1'),
                unit:    UNIT_FOR[m], // derived; UI is locked anyway
                code:    el('f_code').value,
                notes:   el('f_notes').value
              };
              el('status').textContent = 'Saving…';
              skp('saveItem', JSON.stringify(payload));
              setDirty(false);
            }

            function assign(){
              if(!current) return;
              skp('assignToSelection', current);
            }

            function remove(){
              if(!current) return;
              skp('removeFromSelection', current);
            }

            function del(){
              if(!current) return;
              if(confirm('Delete this line item from the entire model?')) {
                skp('deleteItem', current);
                current = null;
                el('status').textContent = '';
              }
            }

            function create(){
              const m = el('new_measure').value;
              const payload = {
                name:    el('new_name').value || 'Unnamed',
                measure: m,
                factor:  parseFloat(el('new_factor').value || '1'),
                unit:    UNIT_FOR[m], // derived
                code:    el('new_code').value || '',
                notes:   el('new_notes').value || ''
              };
              skp('createItem', JSON.stringify(payload));
              el('new_name').value = '';
            }

            // Called by Ruby to load data
            function loadData(rows, all){
                // rows: [{ item_id, name, code, measure, unit, qty, notes }]
                items   = Array.isArray(rows) ? rows : [];
                catalog = all || {};

                render(); // repaints list and keeps active-row highlight

                if (current && !catalog[current]) {
                    // the item we were editing was deleted/renamed → clear selection
                    current = null;
                    const s = el('status'); if (s) s.textContent = '';
                    if (typeof setDirty === 'function') setDirty(false);
                } else if (current) {
                    // post-save confirmation
                    const s = el('status');
                    if (s) {
                    s.textContent = 'Saved ✓';
                    setTimeout(() => { if (s.textContent === 'Saved ✓') s.textContent = ''; }, 1800);
                    }
                    if (typeof setDirty === 'function') setDirty(false);
                }
            }


            function rebuildIndex(){ skp('rebuildIndex', ''); }

            function skp(action, payload){
              if (window.sketchup && window.sketchup[action]) {
                window.sketchup[action](payload);
              }
            }

            // Wire UI
            el('search').addEventListener('input', render);
            el('new_measure').addEventListener('change', ()=> setUnitSelect(el('new_unit'), el('new_measure').value));
            el('f_measure').addEventListener('change', onMeasureChange);
            ['f_name','f_code','f_measure','f_factor','f_notes'].forEach(id=>{
                const e = el(id);
                if (e) e.addEventListener('input', ()=> setDirty(true));
                if (e && e.tagName === 'SELECT') e.addEventListener('change', ()=> setDirty(true));
            });


            return {
              loadData,
              select: ()=> skp('selectForItem', current),
              assign, remove, save, delete: del, create, rebuildIndex
            };
          })();

          document.addEventListener('DOMContentLoaded', function () {
            if (window.sketchup && window.sketchup.panel_ready) {
                window.sketchup.panel_ready('');
            }
          });

        </script>
      </body>
      </html>
      HTML
    end
  end

  # ------------------------------
  # Commands (quick actions)
  # ------------------------------
  module Commands
    module_function

    def open_panel
      Panel.open
    end

    def assign_dialog
      model = Sketchup.active_model
      sel = model.selection
      return UI.messagebox('Select entities first.') if sel.empty?

      prompts  = ['Item name:', 'Measure (area|length|volume|count|material_area):', 'Factor:', 'Code:', 'Notes (e.g., material):']
      defaults = ['Unnamed', 'area', '1.0', '', '']
      values   = UI.inputbox(prompts, defaults, 'Assign Line Item')
      return unless values

      name, measure, factor, code, notes = values
      ms = measure.to_s.downcase.to_sym
      item_id = Util.uid
      item = {
        item_id: item_id,
        name:    name.to_s,
        measure: ms,
        factor:  factor.to_f,
        unit:    Util.unit_for(ms), # ENFORCED
        code:    code.to_s,
        notes:   notes.to_s
      }

      model.start_operation('Assign Takeoff', true)
      sel.each do |e|
        Util.add_item(e, item)
        Registry.add_link(model, item_id, Util.pid(e))
      end
      model.commit_operation
      UI.messagebox("Assigned #{sel.length} entities to #{name} (id: #{item_id}).")
      Panel.refresh rescue nil
    end

    def preview_and_export
      rows = Compute.totals(Sketchup.active_model)
      Export.save_panel(rows: rows)
    end
  end

  # ------------------------------
  # Registration
  # ------------------------------
  unless @loaded
    @loaded = true
    require 'json'
    require 'csv'

    menu = UI.menu('Plugins').add_submenu(EXTENSION_NAME)
    menu.add_item('Open Takeoff Panel…')       { Commands.open_panel }
    menu.add_separator
    menu.add_item('Assign to Line Item…')      { Commands.assign_dialog }
    menu.add_item('Preview & Export CSV…')     { Commands.preview_and_export }

    tb = UI::Toolbar.new(EXTENSION_NAME)
    tb.add_item(UI::Command.new('Panel'){ Commands.open_panel })
    tb.add_item(UI::Command.new('Assign'){ Commands.assign_dialog })
    tb.add_item(UI::Command.new('Export'){ Commands.preview_and_export })
    tb.show

    # Observers: attach to app + current model
    @app_obs ||= AppObs.new
    Sketchup.add_observer(@app_obs)

    # Also attach to the active model now (so it works without reopening)
    begin
      @model_obs ||= ModelObs.new
      Sketchup.active_model.add_observer(@model_obs)
      AutoIndex.rebuild!(Sketchup.active_model)
    rescue
      # ignore if no active model yet
    end

  end
end
