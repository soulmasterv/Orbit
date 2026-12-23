package space.labbing.jarvisalerts;

import java.util.Locale;

/** Keyword filtering affects forwarding only; the original SMS remains in the device inbox. */
public final class SmsKeywordPolicy {
    private SmsKeywordPolicy() {}

    public static boolean allows(String configured, String body) {
        if (configured == null || configured.trim().isEmpty()) return true;
        String message = body == null ? "" : body.toLowerCase(Locale.ROOT);
        String[] terms = configured.split("[,\\n\\r]+", -1);
        for (String term : terms) {
            String keyword = term.trim().toLowerCase(Locale.ROOT);
            if (!keyword.isEmpty() && message.contains(keyword)) return false;
        }
        return true;
    }
}
