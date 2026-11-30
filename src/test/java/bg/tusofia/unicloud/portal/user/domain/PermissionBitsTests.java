package bg.tusofia.unicloud.portal.user.domain;

import org.junit.jupiter.api.Test;

import java.util.Arrays;
import java.util.EnumSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Bits are published: stored masks and module teams depend on them (docs/sso.md). A bit never
 * moves, and a new permission takes the next free one.
 */
class PermissionBitsTests {

    @Test
    void everyPermissionKeepsItsBit() {
        Map<String, Integer> published = new LinkedHashMap<>();
        published.put("STAFF_CREATE", 0);
        published.put("STUDENT_CREATE", 1);
        published.put("STUDENT_PROFILE_READ_OWN", 2);
        published.put("STUDENT_PROFILE_READ_ANY", 3);
        published.put("STUDENT_PROFILE_READ_ENROLLED", 4);
        published.put("COURSE_CREATE_MODIFY", 5);
        published.put("COURSE_OFFERING_READ", 6);
        published.put("COURSE_OFFERING_CREATE_MODIFY", 7);
        published.put("ENROLLMENT_REQUEST_CREATE", 8);
        published.put("ENROLLMENT_REQUEST_ACCEPT_REJECT", 9);
        published.put("STUDENT_PROFILE_READ_FACULTY", 10);
        published.put("EVENT_CREATE_MODIFY", 11);
        published.put("EVENT_CREATE_MODIFY_ANY", 12);
        published.put("CANTEEN_MENU_CREATE_MODIFY", 13);
        published.put("LOST_ITEM_CREATE_MODIFY_ANY", 14);

        assertThat(Arrays.stream(Permission.values()).map(Enum::name))
                .as("declared in bit order, so lists on the wire come out in bit order")
                .containsExactlyElementsOf(published.keySet());
        published.forEach((name, bit) ->
                assertThat(Permission.valueOf(name).getMask()).as(name).isEqualTo(1L << bit));
    }

    @Test
    void theEventCanteenAndLostItemBitsRoundTrip() {
        long mask = (1L << 11) | (1L << 12) | (1L << 13) | (1L << 14);

        assertThat(Permission.fromMask(mask)).containsExactly(
                Permission.EVENT_CREATE_MODIFY,
                Permission.EVENT_CREATE_MODIFY_ANY,
                Permission.CANTEEN_MENU_CREATE_MODIFY,
                Permission.LOST_ITEM_CREATE_MODIFY_ANY);
        assertThat(Permission.fromMask(mask | Permission.COURSE_OFFERING_READ.getMask()))
                .containsExactly(
                        Permission.COURSE_OFFERING_READ,
                        Permission.EVENT_CREATE_MODIFY,
                        Permission.EVENT_CREATE_MODIFY_ANY,
                        Permission.CANTEEN_MENU_CREATE_MODIFY,
                        Permission.LOST_ITEM_CREATE_MODIFY_ANY);
    }

    @Test
    void noRoleGetsTheNewBitsByDefault() {
        // So the masks already stored, and the role defaults module teams read, stay as they are
        Map<Role, Long> defaults = Map.of(
                Role.ADMIN, 1L,
                Role.INSPECTOR, 234L,
                Role.TEACHER, 592L,
                Role.DEAN, 1088L,
                Role.STUDENT, 324L);
        assertThat(EnumSet.allOf(Role.class)).containsExactlyInAnyOrderElementsOf(defaults.keySet());
        defaults.forEach((role, mask) ->
                assertThat(role.getDefaultPermissions()).as(role.name()).isEqualTo(mask));

        List<Permission> added = List.of(
                Permission.EVENT_CREATE_MODIFY,
                Permission.EVENT_CREATE_MODIFY_ANY,
                Permission.CANTEEN_MENU_CREATE_MODIFY,
                Permission.LOST_ITEM_CREATE_MODIFY_ANY);
        for (Role role : Role.values()) {
            assertThat(Permission.fromMask(role.getDefaultPermissions())).as(role.name()).doesNotContainAnyElementsOf(added);
        }
    }
}
