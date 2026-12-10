package com.commitai.commit_ai

import android.accounts.AbstractAccountAuthenticator
import android.accounts.Account
import android.accounts.AccountAuthenticatorResponse
import android.accounts.AccountManager
import android.app.Service
import android.content.AbstractThreadedSyncAdapter
import android.content.ContentProviderClient
import android.content.ContentProviderOperation
import android.content.Context
import android.content.Intent
import android.content.SyncResult
import android.net.Uri
import android.os.Bundle
import android.os.IBinder
import android.provider.ContactsContract
import android.provider.ContactsContract.CommonDataKinds.Phone
import android.provider.ContactsContract.CommonDataKinds.StructuredName
import android.provider.ContactsContract.Data
import android.provider.ContactsContract.RawContacts
import org.json.JSONArray

/**
 * "Commit Call voice call" / "Commit Call video call" on people in the phone's own Contacts app,
 * the way WhatsApp does it: tap one and the call starts in Commit Call, no need to open it first.
 *
 * Only people already in the user's address book who are also on Commit Call get the rows; each
 * row is attached to their existing contact (nothing new appears in the contact list). The rows
 * live under a hidden "Commit Call" account and are removed when the user signs out.
 */
object ContactsLink {
    const val ACCOUNT_TYPE = "com.commitai.commit_ai.account"
    const val VOICE = "vnd.android.cursor.item/vnd.com.commitai.call.voice"
    const val VIDEO = "vnd.android.cursor.item/vnd.com.commitai.call.video"

    private fun account(ctx: Context): Account {
        val acc = Account("Commit Call", ACCOUNT_TYPE)
        val am = AccountManager.get(ctx)
        if (am.getAccountsByType(ACCOUNT_TYPE).none { it.name == acc.name }) {
            am.addAccountExplicitly(acc, null, null)
        }
        return acc
    }

    private fun asSyncAdapter(uri: Uri, acc: Account): Uri = uri.buildUpon()
        .appendQueryParameter(ContactsContract.CALLER_IS_SYNCADAPTER, "true")
        .appendQueryParameter(RawContacts.ACCOUNT_NAME, acc.name)
        .appendQueryParameter(RawContacts.ACCOUNT_TYPE, acc.type)
        .build()

    /** Remove every Commit Call row (sign-out, or before writing a fresh set). */
    fun clear(ctx: Context) {
        val am = AccountManager.get(ctx)
        for (acc in am.getAccountsByType(ACCOUNT_TYPE)) {
            ctx.contentResolver.delete(asSyncAdapter(RawContacts.CONTENT_URI, acc),
                "${RawContacts.ACCOUNT_TYPE}=?", arrayOf(ACCOUNT_TYPE))
        }
    }

    /** The phone's own raw contacts for this number (the contact we attach the rows to). */
    private fun deviceRawContacts(ctx: Context, phone: String): Pair<String, List<Long>>? {
        val lookup = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(phone))
        val contactId: Long
        val name: String
        ctx.contentResolver.query(lookup, arrayOf(ContactsContract.PhoneLookup._ID, ContactsContract.PhoneLookup.DISPLAY_NAME),
            null, null, null)?.use { c ->
            if (!c.moveToFirst()) return null
            contactId = c.getLong(0)
            name = c.getString(1) ?: return null
        } ?: return null
        val raws = mutableListOf<Long>()
        ctx.contentResolver.query(RawContacts.CONTENT_URI, arrayOf(RawContacts._ID, RawContacts.ACCOUNT_TYPE),
            "${RawContacts.CONTACT_ID}=?", arrayOf(contactId.toString()), null)?.use { c ->
            while (c.moveToNext()) if (c.getString(1) != ACCOUNT_TYPE) raws.add(c.getLong(0))
        }
        return if (raws.isEmpty()) null else name to raws
    }

    /**
     * [json]: `[{"user_id": "...", "phone": "+234...", "name": "Bello"}]`: people on Commit Call.
     * Returns how many contacts got the rows.
     */
    fun sync(ctx: Context, json: String): Int {
        val acc = account(ctx)
        clear(ctx)
        val people = JSONArray(json)
        var linked = 0
        for (i in 0 until people.length()) {
            val p = people.getJSONObject(i)
            val userId = p.optString("user_id").ifEmpty { null } ?: continue
            val phone = p.optString("phone").ifEmpty { null } ?: continue
            val (name, raws) = deviceRawContacts(ctx, phone) ?: continue
            val ops = ArrayList<ContentProviderOperation>()
            ops.add(ContentProviderOperation.newInsert(asSyncAdapter(RawContacts.CONTENT_URI, acc))
                .withValue(RawContacts.ACCOUNT_NAME, acc.name)
                .withValue(RawContacts.ACCOUNT_TYPE, acc.type)
                .withValue(RawContacts.SYNC1, userId)
                .build())
            fun data(mime: String, vararg values: Pair<String, String>) {
                val b = ContentProviderOperation.newInsert(asSyncAdapter(Data.CONTENT_URI, acc))
                    .withValueBackReference(Data.RAW_CONTACT_ID, 0)
                    .withValue(Data.MIMETYPE, mime)
                for ((k, v) in values) b.withValue(k, v)
                ops.add(b.build())
            }
            data(StructuredName.CONTENT_ITEM_TYPE, StructuredName.DISPLAY_NAME to name)
            data(Phone.CONTENT_ITEM_TYPE, Phone.NUMBER to phone, Phone.TYPE to Phone.TYPE_MOBILE.toString())
            data(VOICE, Data.DATA1 to userId, Data.DATA2 to "Commit Call", Data.DATA3 to "Voice call $phone", Data.DATA4 to name)
            data(VIDEO, Data.DATA1 to userId, Data.DATA2 to "Commit Call", Data.DATA3 to "Video call $phone", Data.DATA4 to name)
            // Attach to the person's existing contact, so they don't appear twice.
            for (raw in raws) {
                ops.add(ContentProviderOperation.newUpdate(ContactsContract.AggregationExceptions.CONTENT_URI)
                    .withValue(ContactsContract.AggregationExceptions.TYPE, ContactsContract.AggregationExceptions.TYPE_KEEP_TOGETHER)
                    .withValue(ContactsContract.AggregationExceptions.RAW_CONTACT_ID1, raw)
                    .withValueBackReference(ContactsContract.AggregationExceptions.RAW_CONTACT_ID2, 0)
                    .build())
            }
            try {
                ctx.contentResolver.applyBatch(ContactsContract.AUTHORITY, ops)
                linked++
            } catch (_: Exception) {
                // One bad entry must not stop the rest.
            }
        }
        return linked
    }

    /** A tap on one of our rows in the Contacts app: who to call, and whether it's video. */
    fun fromIntent(ctx: Context, intent: Intent?): Map<String, Any>? {
        val uri = intent?.data ?: return null
        if (intent.action != Intent.ACTION_VIEW || uri.authority != ContactsContract.AUTHORITY) return null
        ctx.contentResolver.query(uri, arrayOf(Data.MIMETYPE, Data.DATA1, Data.DATA4), null, null, null)?.use { c ->
            if (!c.moveToFirst()) return null
            val mime = c.getString(0)
            if (mime != VOICE && mime != VIDEO) return null
            return mapOf("action" to "call", "user_id" to (c.getString(1) ?: return null),
                "name" to (c.getString(2) ?: "Commit Call user"), "video" to (mime == VIDEO))
        }
        return null
    }
}

/** Android needs an account "authenticator" for the hidden Commit Call contacts account. */
class CommitAuthenticator(ctx: Context) : AbstractAccountAuthenticator(ctx) {
    override fun editProperties(r: AccountAuthenticatorResponse?, t: String?) = null
    override fun addAccount(r: AccountAuthenticatorResponse?, t: String?, a: String?, f: Array<out String>?, o: Bundle?) = null
    override fun confirmCredentials(r: AccountAuthenticatorResponse?, a: Account?, o: Bundle?) = null
    override fun getAuthToken(r: AccountAuthenticatorResponse?, a: Account?, t: String?, o: Bundle?) = null
    override fun getAuthTokenLabel(t: String?) = null
    override fun updateCredentials(r: AccountAuthenticatorResponse?, a: Account?, t: String?, o: Bundle?) = null
    override fun hasFeatures(r: AccountAuthenticatorResponse?, a: Account?, f: Array<out String>?) = null
}

class AuthenticatorService : Service() {
    private val auth by lazy { CommitAuthenticator(this) }
    override fun onBind(intent: Intent?): IBinder? = auth.iBinder
}

/** The Contacts app finds how to show our rows (contacts.xml) through a sync adapter; the app
 *  itself writes the rows, so the sync does nothing. */
class ContactsSyncService : Service() {
    private val adapter by lazy {
        object : AbstractThreadedSyncAdapter(this, true) {
            override fun onPerformSync(a: Account?, e: Bundle?, auth: String?, p: ContentProviderClient?, r: SyncResult?) {}
        }
    }
    override fun onBind(intent: Intent?): IBinder? = adapter.syncAdapterBinder
}
