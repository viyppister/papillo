package com.lite.iptv

import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import androidx.recyclerview.widget.RecyclerView

/** Adaptateur générique minimaliste (une seule classe pour groupes et chaînes). */
class Adapter<T>(
    private val layout: Int,
    private val bind: (View, T) -> Unit,
    private val click: (T) -> Unit
) : RecyclerView.Adapter<Adapter.VH>() {

    val data = ArrayList<T>()

    class VH(v: View) : RecyclerView.ViewHolder(v)

    override fun onCreateViewHolder(p: ViewGroup, t: Int) = VH(LayoutInflater.from(p.context).inflate(layout, p, false))
    override fun getItemCount() = data.size
    override fun onBindViewHolder(h: VH, i: Int) {
        val d = data[i]
        bind(h.itemView, d)
        h.itemView.setOnClickListener { click(d) }
    }

    fun set(l: List<T>) { data.clear(); data.addAll(l); notifyDataSetChanged() }
    fun add(l: List<T>) { val s = data.size; data.addAll(l); notifyItemRangeInserted(s, l.size) }
}
